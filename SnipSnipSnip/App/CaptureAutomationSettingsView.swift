import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct CaptureAutomationSettingsView: View {
    @ObservedObject var lifecycle: AppLifecycleModel
    @ObservedObject var capture: CaptureWorkflowModel
    @ObservedObject var permissions: PermissionWorkflowModel
    @ObservedObject var documents: DocumentWorkflowModel
    @ObservedObject var clipboard: ClipboardWorkflowModel
    @ObservedObject var video: VideoWorkflowModel
    @ObservedObject var guide: GuideWorkflowModel
    @ObservedObject var archive: ArchiveWorkflowModel
    @ObservedObject var tools: ToolWorkflowModel
    @ObservedObject var quickControls: QuickControlsModel
    let capabilities: AppCapabilitySnapshot
    let clock: any ClockProviding
    let requestOnboardingPresentation: () -> Void
    let checkForProUpdates: () -> Void
    let resetPreferencesToDefaults: () -> Void
    @State private var isShowingResetDefaultsConfirmation = false
    @State private var isShowingClearClipboardConfirmation = false
    @State private var isShowingClearSnipHistoryConfirmation = false
    @State private var isImportingGuideLogo = false
    @State private var launchAtLoginErrorMessage: String?
    @State private var settingsSearch = ""
    @State private var searchNavigation: SettingsSearchNavigation?
    @State private var uiMapAdvancedExpanded = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 8) {
                TextField("Search Settings", text: $settingsSearch)
                    .textFieldStyle(.roundedBorder)
                    .padding(.horizontal, 12).padding(.top, 12)
                    .accessibilityIdentifier("settings.search")
                    .onSubmit {
                        if let result = settingsSearchResults.first { selectSearchResult(result) }
                    }
                if settingsSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    List(selection: settingsSelection) {
                        ForEach(visibleSettingsTabs, id: \.self) { tab in
                            Label(tab.title, systemImage: tab.symbol).tag(tab)
                        }
                    }
                    .listStyle(.sidebar)
                } else {
                    List {
                        ForEach(settingsSearchResults) { result in
                            Button {
                                selectSearchResult(result)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(result.title)
                                    Text(result.breadcrumb)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 3)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("settings.result.\(result.id)")
                        }
                    }
                    .listStyle(.sidebar)
                    .overlay {
                        if settingsSearchResults.isEmpty {
                            ContentUnavailableView.search(text: settingsSearch)
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 260)
        } detail: {
            settingsDetail
                .environment(\.settingsSearchNavigation, searchNavigation)
        }
        .frame(minWidth: 820, idealWidth: 900, minHeight: 600, idealHeight: 680)
        .onChange(of: settingsSearch) { _, query in
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                searchNavigation = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refreshPermissions()
            clipboard.monitor.refreshAccessPolicy()
        }
        .task {
            permissions.refreshPermissions()
            clipboard.monitor.refreshAccessPolicy()
            lifecycle.refreshLaunchAtLoginStatus()
        }
        .fileImporter(isPresented: $isImportingGuideLogo, allowedContentTypes: [.image]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
            guide.setDefaultLogo(image)
        }
        .alert("Couldn't Update Launch at Login", isPresented: Binding(get: {
            launchAtLoginErrorMessage != nil
        }, set: { isPresented in
            if !isPresented {
                launchAtLoginErrorMessage = nil
            }
        })) {
            Button("OK", role: .cancel) {
                launchAtLoginErrorMessage = nil
            }

            Button("Open Login Items") {
                lifecycle.openLaunchAtLoginSettings()
                launchAtLoginErrorMessage = nil
            }
        } message: {
            Text(launchAtLoginErrorMessage ?? "")
        }
        .confirmationDialog("Reset all settings to defaults?", isPresented: $isShowingResetDefaultsConfirmation, titleVisibility: .visible) {
            Button("Reset All Settings", role: .destructive) {
                resetPreferencesToDefaults()
            }

            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This keeps your current documents, Snip History, and Recycle Bin contents, but it restores settings values to their shipped defaults.")
        }
        .confirmationDialog("Permanently delete Clipboard History?", isPresented: $isShowingClearClipboardConfirmation, titleVisibility: .visible) {
            Button("Permanently Delete Clipboard History", role: .destructive, action: clipboard.clearClipboardHistory)
        } message: {
            Text("This permanently removes pinned and unpinned clipboard items from this Mac.")
        }
        .confirmationDialog(
            "Permanently delete Snip History and empty the Recycle Bin?",
            isPresented: $isShowingClearSnipHistoryConfirmation,
            titleVisibility: .visible
        ) {
            Button("Permanently Delete Everything", role: .destructive, action: archive.clearArchive)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently removes every saved screenshot version and deleted screenshot from this Mac. This cannot be undone.")
        }

    }


    private var settingsSelection: Binding<AppSettingsTab?> {
        Binding(get: { lifecycle.selectedSettingsTab }, set: {
            if let tab = $0 {
                searchNavigation = nil
                lifecycle.selectedSettingsTab = tab
            }
        })
    }

    private var visibleSettingsTabs: [AppSettingsTab] {
        AppSettingsTab.allCases.filter {
            $0 != .guide || capabilities.isEnabled(.guideCapture)
        }
    }

    private var settingsSearchResults: [SettingsSearchResult] {
        SettingsSearchResult.search(settingsSearch, capabilities: capabilities).filter {
            switch $0.id {
            case "capture.selectedDisplay": capture.screenshotFullscreenDisplayMode == .selectedDisplay
            case "recording.selectedDisplay": video.recordingPreferences.fullscreenDisplayMode == .selectedDisplay
            case "privacy.accessibility": shouldShowAccessibilityPermissionDiagnostics
            default: true
            }
        }
    }

    private func selectSearchResult(_ result: SettingsSearchResult) {
        lifecycle.selectedSettingsTab = result.tab
        if let page = result.libraryPage { lifecycle.selectedLibrarySettingsSection = page }
        if result.id.hasPrefix("capture.uiMap") { uiMapAdvancedExpanded = true }
        searchNavigation = SettingsSearchNavigation(targetID: result.id)
        AppAccessibility.announce(String(localized: "Setting \(result.title) in \(result.breadcrumb)."))
    }

    @ViewBuilder
    private var settingsDetail: some View {
        switch lifecycle.selectedSettingsTab {
        case .general: generalSettings
        case .capture: captureSettings
        case .presets: presetsSettings
        case .editorOutput: editorOutputSettings
        case .shortcuts: shortcutsSettings
        case .recording: recordingSettings
        case .guide: guideSettings
        case .library: librarySettings
        case .privacy: privacySettings
        }
    }

    private var generalSettings: some View {
        SettingsTabContainer(
                title: "General",
                summary: "Startup, background behavior, Help, updates, and settings recovery."
            ) {
                Section("Startup") {
                    Toggle("Launch \(AppBranding.displayName) at Login", isOn: launchAtLoginBinding)
                        .settingsSearchTarget("general.launchLogin")

                    HStack {
                        Label("Status", systemImage: lifecycle.launchAtLoginStatus.systemImage)
                        Spacer(minLength: 12)
                        Text(lifecycle.launchAtLoginStatus.stateLabel)
                            .foregroundStyle(launchAtLoginStatusColor)
                    }

                    SettingsHelpText(lifecycle.launchAtLoginStatus.detail)

                    if lifecycle.launchAtLoginStatus.needsSystemSettingsApproval || lifecycle.launchAtLoginStatus == .unavailable {
                        Button("Open Login Items in System Settings", action: lifecycle.openLaunchAtLoginSettings)
                    }

                    Toggle("Confirm Before Quitting", isOn: $lifecycle.confirmsBeforeQuitting)
                        .settingsSearchTarget("general.confirmQuit")
                    SettingsHelpText("Command-Q and Quit \(AppBranding.displayName) ask whether to run in the background or quit so the menu bar icon, shortcuts, and clipboard history stay available unless this is turned off.")
                }

                Section("Help & Onboarding") {
                    Button("Show Onboarding Again", action: requestOnboardingPresentation)
                        .settingsSearchTarget("general.onboarding")
                    Button("Open Support Page") {
                        openURL(AppLinks.support)
                    }
                        .settingsSearchTarget("general.support")

                    if capabilities.isEnabled(.proUpdateCheck) {
                        Button(
                            lifecycle.isCheckingProUpdates ? "Checking for Pro Updates..." : "Check for Pro Updates...",
                            action: checkForProUpdates
                        )
                            .settingsSearchTarget("general.updates")
                        .disabled(lifecycle.isCheckingProUpdates)
                    }

                    SettingsHelpText(capabilities.isEnabled(.proUpdateCheck)
                        ? "Replay onboarding whenever you want a guided walkthrough. Support requests and feature requests start from the support page. Pro update checks compare the latest stable GitHub version and build number and send you there to download the package."
                        : "Replay onboarding whenever you want a guided walkthrough. Support requests and feature requests start from the support page.")
                }

                Section("Support SnipSnipSnip") {
                    if let review = AppLinks.appStoreReview(for: capabilities) {
                        Text("SnipSnipSnip is free and open source. If it’s become part of your day, an honest review helps others discover it.")
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Your feedback also helps me decide what to build next.")
                            .fixedSize(horizontal: false, vertical: true)
                        Button(review.title) { documents.openAppStoreReviewPage() }
                            .settingsSearchTarget("general.rate")
                    }
                    Button("Send Feedback") {
                        openURL(AppLinks.feedback)
                    }
                    .settingsSearchTarget("general.feedback")
                }

                Section("Quick Controls") {
                    Toggle(
                        "Show Quick Controls when \(AppBranding.displayName) starts",
                        isOn: quickControlsStartupBinding
                    )
                        .settingsSearchTarget("general.quickControlsStartup")
                    .accessibilityIdentifier("settings.quickControls.showOnAppLaunch")

                    HStack {
                        if quickControls.isVisible {
                            Label("Dock Visible", systemImage: "rectangle.on.rectangle")
                                .foregroundStyle(.secondary)
                        } else {
                            Label("Dock Hidden", systemImage: "slider.horizontal.3")
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Customize Quick Controls…") {
                            quickControls.showCustomization()
                        }
                            .settingsSearchTarget("general.customizeQuickControls")

                        Button(quickControls.isVisible ? "Hide Quick Controls" : "Show Quick Controls") {
                            quickControls.toggleVisibility()
                        }
                    }

                    SettingsHelpText("Quick Controls appear at startup by default. Hiding the dock now does not change its startup setting. Use Customize Quick Controls to choose and arrange its controls, or show the dock from the main window, Capture menu, or menu bar icon. Quick Controls are excluded from screenshots, Guides, and videos captured by SnipSnipSnip.")
                }

                Section("Reset Settings") {
                    Button("Reset All Settings to Defaults", role: .destructive) {
                        isShowingResetDefaultsConfirmation = true
                    }
                        .settingsSearchTarget("general.reset")
                    .disabled(!canResetPreferencesToDefaults)

                    SettingsHelpText("This restores capture, shortcuts, recording, output, Snip Library, naming, privacy, and Quick Controls settings to their default values. It does not delete Snip History or Recycle Bin items.")
                }
            }
    }

    private var captureSettings: some View {
        SettingsTabContainer(
                title: "Capture",
                summary: "Screenshot behavior and specialized screen tools."
            ) {
                Section("Screenshot Capture") {
                    Toggle("Include Cursor as Editable Overlay", isOn: $capture.screenshotIncludesCursor)
                        .settingsSearchTarget("capture.cursor")
                    SettingsHelpText("When enabled, region, window, frontmost-window, screen, and repeat screenshots add the current cursor as a movable, resizable, removable overlay. Scrolling Capture always excludes the cursor while stitching.")

                    Picker("After Selecting a Region", selection: regionCaptureCommitModeBinding) {
                        ForEach(RegionCaptureCommitMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                        .settingsSearchTarget("capture.regionCommit")
                    SettingsHelpText(capture.regionCapturePreferences.commitMode.detail)

                    Picker("Screen Capture", selection: $capture.screenshotFullscreenDisplayMode) {
                        ForEach(ScreenshotFullscreenDisplayMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                        .settingsSearchTarget("capture.screenSource")

                    if capture.screenshotFullscreenDisplayMode == .selectedDisplay {
                        Picker("Selected Display", selection: selectedScreenshotDisplayIDBinding) {
                            ForEach(availableDisplayOptions(preferredID: capture.selectedScreenshotFullscreenDisplayID)) { option in
                                Text(option.name).tag(Optional(option.id))
                            }
                        }
                            .settingsSearchTarget("capture.selectedDisplay")
                    }

                    SettingsHelpText(capture.screenshotFullscreenDisplayMode.detail)

                    if capabilities.isEnabled(.uiMap) {
                        DisclosureGroup("Advanced", isExpanded: $uiMapAdvancedExpanded) {
                            VStack(alignment: .leading, spacing: 10) {
                                Toggle("Enable UI Map for Window captures", isOn: uiMapBinding)
                                    .settingsSearchTarget("capture.uiMapEnabled")
                                SettingsHelpText("Save available names, roles, identifiers, and locations of visible interface elements when capturing a window. Region, screen, scrolling, recording, and connected-device captures do not include UI Map metadata.")

                                UIMapAccessView(permissions: permissions, capabilities: capabilities)

                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Pinned UI Map Overlay Defaults")
                                        .font(.subheadline.weight(.semibold))

                                    Toggle("Show outline", isOn: uiMapPinnedOverlayDefaultsBinding(\.showsOutline))
                                        .settingsSearchTarget("capture.uiMapOutline")
                                    Toggle("Show source", isOn: uiMapPinnedOverlayDefaultsBinding(\.showsSource))
                                        .settingsSearchTarget("capture.uiMapSource")
                                    Toggle("Show name", isOn: uiMapPinnedOverlayDefaultsBinding(\.showsLabel))
                                        .settingsSearchTarget("capture.uiMapName")
                                    Toggle("Show accessibility label", isOn: uiMapPinnedOverlayDefaultsBinding(\.showsAccessibilityLabel))
                                        .settingsSearchTarget("capture.uiMapAccessibilityLabel")
                                    Toggle("Show identifier", isOn: uiMapPinnedOverlayDefaultsBinding(\.showsIdentifier))
                                        .settingsSearchTarget("capture.uiMapIdentifier")
                                    Toggle("Show role", isOn: uiMapPinnedOverlayDefaultsBinding(\.showsRole))
                                        .settingsSearchTarget("capture.uiMapRole")
                                    Toggle("Show value", isOn: uiMapPinnedOverlayDefaultsBinding(\.showsValue))
                                        .settingsSearchTarget("capture.uiMapValue")
                                    Toggle("Show coordinates", isOn: uiMapPinnedOverlayDefaultsBinding(\.showsCoordinates))
                                        .settingsSearchTarget("capture.uiMapCoordinates")
                                    Toggle("Show dimensions", isOn: uiMapPinnedOverlayDefaultsBinding(\.showsDimensions))
                                        .settingsSearchTarget("capture.uiMapDimensions")
                                    Toggle("Show owning app", isOn: uiMapPinnedOverlayDefaultsBinding(\.showsOwningApplication))
                                        .settingsSearchTarget("capture.uiMapOwningApp")
                                    Toggle("Show bundle identifier", isOn: uiMapPinnedOverlayDefaultsBinding(\.showsBundleIdentifier))
                                        .settingsSearchTarget("capture.uiMapBundleIdentifier")
                                    Toggle("Show parent hierarchy", isOn: uiMapPinnedOverlayDefaultsBinding(\.showsParentHierarchy))
                                        .settingsSearchTarget("capture.uiMapParent")
                                }

                                SettingsHelpText("Choose which details are shown by default when pinned UI Map elements are rendered on copied, shared, or exported screenshots.")

                                if capture.windowUIMapNeedsAccessibilityAccess {
                                    HStack(alignment: .firstTextBaseline) {
                                        Label("Window UI Map needs Accessibility access before metadata can be captured.", systemImage: "lock.trianglebadge.exclamationmark.fill")
                                            .foregroundStyle(.orange)

                                        Spacer()

                                        Button("Set Up") {
                                            permissions.requestAccessibilityAccess()
                                        }
                                        .disabled(permissions.activePermissionRequest != nil)
                                    }
                                }
                            }
                        }
                    }
                }

                Section("Screen Ruler") {
                    if tools.screenRulerCoordinator.hasActiveRulers {
                        Button("Close All Screen Rulers", action: tools.closeAllScreenRulers)
                    }

                    Toggle("Show Mouse Distance", isOn: screenRulerBinding(\.showsMouseDistance))
                        .settingsSearchTarget("capture.mouseDistance")
                    Toggle("Show Half Markers", isOn: screenRulerBinding(\.showsHalfMarkers))
                        .settingsSearchTarget("capture.halfMarkers")

                    Picker("Horizontal Tick Edge", selection: screenRulerBinding(\.horizontalTickEdge)) {
                        ForEach(ScreenRulerHorizontalTickEdge.allCases) { edge in
                            Text(edge.label).tag(edge)
                        }
                    }
                        .settingsSearchTarget("capture.horizontalTickEdge")
                    .pickerStyle(.segmented)

                    Picker("Vertical Tick Edge", selection: screenRulerBinding(\.verticalTickEdge)) {
                        ForEach(ScreenRulerVerticalTickEdge.allCases) { edge in
                            Text(edge.label).tag(edge)
                        }
                    }
                        .settingsSearchTarget("capture.verticalTickEdge")
                    .pickerStyle(.segmented)

                    Picker("Horizontal 0 Origin", selection: screenRulerBinding(\.horizontalOrigin)) {
                        ForEach(ScreenRulerHorizontalOrigin.allCases) { origin in
                            Text(origin.label).tag(origin)
                        }
                    }
                        .settingsSearchTarget("capture.horizontalOrigin")
                    .pickerStyle(.segmented)

                    Picker("Vertical 0 Origin", selection: screenRulerBinding(\.verticalOrigin)) {
                        ForEach(ScreenRulerVerticalOrigin.allCases) { origin in
                            Text(origin.label).tag(origin)
                        }
                    }
                        .settingsSearchTarget("capture.verticalOrigin")
                    .pickerStyle(.segmented)

                    HStack {
                        Text("Opacity")
                        Spacer(minLength: 12)
                        Text(tools.screenRulerPreferences.opacityDescription)
                            .foregroundStyle(.secondary)
                    }

                    Slider(value: screenRulerOpacityBinding, in: 0.35...1, step: 0.01)
                        .settingsSearchTarget("capture.rulerOpacity")

                    HStack {
                        Text("Tick Spacing")
                        Spacer(minLength: 12)
                        Text(tools.screenRulerPreferences.tickSpacingDescription)
                            .foregroundStyle(.secondary)
                    }

                    Slider(value: screenRulerTickSpacingBinding, in: 4...50, step: 1)
                        .settingsSearchTarget("capture.tickSpacing")

                    Stepper(value: screenRulerMajorTickBinding, in: 2...20, step: 1) {
                        Text("Major Tick Every: \(tools.screenRulerPreferences.majorTickEvery)")
                    }
                        .settingsSearchTarget("capture.majorTick")

                    SettingsHelpText("Screen rulers are floating, resizable overlays. Click a ruler once to cycle through tick edge and zero-origin combinations, or set the default horizontal and vertical ruler positions here. Visible rulers are included in screenshots when the captured area contains them.")
                }

                Section("Screen Inspector") {
                    Button(tools.screenInspectorCoordinator.isVisible ? "Show Screen Inspector" : "Open Screen Inspector") {
                        tools.presentScreenInspector()
                    }

                    if tools.screenInspectorCoordinator.isVisible {
                        Button("Close Screen Inspector", action: tools.closeScreenInspector)
                    }

                    Picker("Zoom Level", selection: screenInspectorBinding(\.zoomLevel)) {
                        ForEach(ScreenInspectorZoomLevel.allCases) { zoomLevel in
                            Text(zoomLevel.label).tag(zoomLevel)
                        }
                    }
                        .settingsSearchTarget("capture.zoom")
                    .pickerStyle(.segmented)

                    Toggle("Show Pixel Grid", isOn: screenInspectorBinding(\.showsPixelGrid))
                        .settingsSearchTarget("capture.pixelGrid")
                    Toggle("Show Crosshair", isOn: screenInspectorBinding(\.showsCrosshair))
                        .settingsSearchTarget("capture.crosshair")

                    SettingsHelpText("Screen Inspector is a floating live magnifier that samples pixels under the cursor, shows coordinates and color values, and can stay visible while you work in other apps.")
                }
            }
    }

    private var presetsSettings: some View {
        SettingsTabContainer(
                title: "Presets",
                summary: "Saved screenshot setups for repeating common captures quickly."
            ) {
                Section("Capture Presets") {
                    SettingsHelpText("Presets rerun a saved screenshot target with the timer, cursor, display, region, and Window UI Map options captured when the preset was created.")

                    if capture.capturePresets.isEmpty {
                        SettingsHelpText("Capture a screenshot, then choose Presets > Save Last Capture as Preset to add it here.")
                        Button("Open Capture Window") {
                            lifecycle.requestMainWindowPresentation()
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(capture.capturePresets) { preset in
                                capturePresetRow(preset)
                            }
                        }
                    }
                }
                    .settingsSearchTarget("presets.presets")
            }
    }

    private var editorOutputSettings: some View {
        SettingsTabContainer(
                title: "Editor & Output",
                summary: "Editor defaults, canvas aids, Polish resources, naming, and rendered output."
            ) {
                Section("After Capture") {
                    Toggle("Show Capture Preview", isOn: $documents.showsCapturePreview)
                        .settingsSearchTarget("editorOutput.preview")
                    SettingsHelpText("Off by default so screenshots open in the editor immediately. Turn on to show a small preview with Copy, Edit, Export, and drag actions instead. Private Capture, explicit presets, and multi-image workflows still open their intended destination.")
                }
                Section("Naming") {
                    TextField("Filename Template", text: $capture.screenshotFilenameTemplate)
                        .settingsSearchTarget("editorOutput.filename")

                    SettingsHelpText("Filename tokens: {kind}, {source}, {width}, {height}, {format}, and date patterns such as {yyyy-MM-dd-HH-mm-ss}.")
                }

                Section("Export & Sharing") {
                    Picker("Drag-Out Format", selection: $capture.screenshotDragOutFormat) {
                        ForEach(ImageExportFormat.allCases) { format in
                            Text(format.label).tag(format)
                        }
                    }
                        .settingsSearchTarget("editorOutput.dragFormat")

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("JPEG Quality")
                            Spacer(minLength: 12)
                            Text("\(Int(round(capture.screenshotJPEGQuality * 100)))%")
                                .foregroundStyle(.secondary)
                        }

                        Slider(value: screenshotJPEGQualityBinding, in: ImageExportOptions.minimumJPEGQuality...ImageExportOptions.maximumJPEGQuality, step: 0.01)
                            .accessibilityLabel("JPEG Quality")
                            .settingsSearchTarget("editorOutput.jpegQuality")
                    }

                    SettingsHelpText("Drag-Out Format controls files delivered by dragging from the screenshot editor. Export chooses its format separately. JPEG Quality applies to JPEG exports and drag-out files. Transparent Polish output automatically uses PNG.")
                }

                Section("Editor") {
                    Picker("Default Tool", selection: $documents.editorStartupToolPreference) {
                        Text(EditorStartupToolPreference.default.label).tag(EditorStartupToolPreference.default)
                        Divider()
                        ForEach(EditorTool.startupDefaultTools) { tool in
                            Text(tool.label).tag(EditorStartupToolPreference.tool(tool))
                        }
                    }
                        .settingsSearchTarget("editorOutput.defaultTool")

                    SettingsHelpText("Choose Last Used to start each new editor session with the tool you selected most recently, or choose a specific tool to always start there.")

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Crop Outside Dimming")
                            Spacer(minLength: 12)
                            Text(documents.editorCropOutsideOverlayDimmingDescription)
                                .foregroundStyle(.secondary)
                        }

                        Slider(value: cropOutsideOverlayAlphaBinding, in: 0...0.9, step: 0.01)
                            .settingsSearchTarget("editorOutput.cropDimming")

                        SettingsHelpText("Controls how dark the area outside the green crop box appears after the editor refocuses on a crop that is larger than the visible stage.")
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("Show Out-of-Capture Crosshatch", isOn: outOfCapturePatternEnabledBinding)
                            .settingsSearchTarget("editorOutput.crosshatch")

                        HStack {
                            Text("Pattern Spacing")
                            Spacer(minLength: 12)
                            Text(documents.editorOutOfCapturePatternSettings.spacingDescription)
                                .foregroundStyle(.secondary)
                        }

                        Slider(value: outOfCapturePatternSpacingBinding, in: 16...96, step: 1)
                            .settingsSearchTarget("editorOutput.patternSpacing")
                            .disabled(!documents.editorOutOfCapturePatternSettings.isEnabled)

                        HStack {
                            Text("Line Opacity")
                            Spacer(minLength: 12)
                            Text(documents.editorOutOfCapturePatternSettings.lineOpacityDescription)
                                .foregroundStyle(.secondary)
                        }

                        Slider(value: outOfCapturePatternLineOpacityBinding, in: 0.05...0.9, step: 0.01)
                            .settingsSearchTarget("editorOutput.lineOpacity")
                            .disabled(!documents.editorOutOfCapturePatternSettings.isEnabled)

                        HStack {
                            Text("Dot Size")
                            Spacer(minLength: 12)
                            Text(documents.editorOutOfCapturePatternSettings.dotDiameterDescription)
                                .foregroundStyle(.secondary)
                        }

                        Slider(value: outOfCapturePatternDotDiameterBinding, in: 2...12, step: 1)
                            .settingsSearchTarget("editorOutput.dotSize")
                            .disabled(!documents.editorOutOfCapturePatternSettings.isEnabled)

                        HStack {
                            Text("Dot Opacity")
                            Spacer(minLength: 12)
                            Text(documents.editorOutOfCapturePatternSettings.dotOpacityDescription)
                                .foregroundStyle(.secondary)
                        }

                        Slider(value: outOfCapturePatternDotOpacityBinding, in: 0.05...1, step: 0.01)
                            .settingsSearchTarget("editorOutput.dotOpacity")
                            .disabled(!documents.editorOutOfCapturePatternSettings.isEnabled)

                        SettingsHelpText("The crosshatch marks canvas space outside the original captured image. It is editor-only and is never included when copying, exporting, sharing, or saving rendered output.")
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Mockups")
                            .font(.subheadline.weight(.semibold))

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Mockup Folder")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(documents.presentationScenesRootDescription)
                                .font(.footnote)
                                .textSelection(.enabled)
                        }

                        HStack {
                            Button("Choose Mockup Folder...", action: documents.choosePresentationScenesRoot)
                                .settingsSearchTarget("editorOutput.mockups")
                            Button("Reveal Mockup Folder", action: documents.revealPresentationScenesRoot)
                            Button("Reset to Default Folder", action: documents.resetPresentationScenesRootToDefault)
                                .disabled(documents.usesDefaultPresentationScenesRoot)
                            Button("Reload Mockups", action: documents.reloadPresentationScenes)
                        }

                        SettingsHelpText("Mockups are sanitized SVG files. \(AppBranding.displayName) manages shipped examples in Bundled and reads custom Mockups from User inside this folder.")
                    }
                }
            }
    }

    private var shortcutsSettings: some View {
        SettingsTabContainer(
                title: "Shortcuts",
                summary: "Global actions and built-in keyboard shortcuts are centralized here."
            ) {
                Section("Global Shortcuts") {
                    Toggle("Enable Global Shortcuts", isOn: automationBinding(\.globalHotkeysEnabled))
                        .settingsSearchTarget("shortcuts.global")

                    ForEach(availableGlobalHotKeyActions, id: \.rawValue) { action in
                        Picker(action.label + " Shortcut", selection: automationHotKeyBinding(for: action)) {
                            ForEach(GlobalHotKeyKey.allCases) { key in
                                Text("Command-Shift-" + key.label).tag(key)
                            }
                        }
                            .settingsSearchTarget("shortcuts.global.\(action.rawValue)")

                        if let warning = capture.automationPreferences.key(for: action).knownSystemConflictWarning {
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
                    }

                    SettingsHelpText("Global shortcuts run while \(AppBranding.displayName) is not frontmost, so the active app keeps those shortcuts when \(AppBranding.displayName) is already focused.")
                }

                Section("Editor Shortcuts") {
                    Toggle("Enable Single-Key Tool Shortcuts", isOn: $documents.editorSingleKeyToolShortcutsEnabled)
                        .settingsSearchTarget("shortcuts.tools")
                    SettingsHelpText("Single-key tool shortcuts work only when the screenshot canvas has focus and text entry is not active.")
                }

                Section("Shortcut Reference") {
                    ShortcutCatalogListView(
                        sections: AppShortcut.catalogSections(
                            preferences: capture.automationPreferences,
                            includesGuideCapture: capabilities.isEnabled(.guideCapture)
                        )
                    )
                    SettingsHelpText("Default global shortcuts can be changed above. Built-in app and editor shortcuts are fixed in this version.")
                }
                    .settingsSearchTarget("shortcuts.reference")
            }
    }

    private var recordingSettings: some View {
        SettingsTabContainer(
                title: "Video",
                summary: "Video quality, frame rate, and optional recording sources are grouped here."
            ) {
                Section("Quality") {
                    Picker("Quality", selection: videoPreferenceBinding(\.quality)) {
                        ForEach(VideoRecordingQuality.allCases) { quality in
                            Text(quality.label).tag(quality)
                        }
                    }
                        .settingsSearchTarget("recording.quality")

                    SettingsHelpText(video.recordingPreferences.quality.detail)

                    Picker("Frame Rate", selection: videoPreferenceBinding(\.frameRate)) {
                        ForEach(VideoRecordingFrameRate.allCases) { frameRate in
                            Text(frameRate.label).tag(frameRate)
                        }
                    }
                        .settingsSearchTarget("recording.frameRate")
                }

                Section("Recording Sources") {
                    Picker("Screen Source", selection: videoPreferenceBinding(\.fullscreenDisplayMode)) {
                        ForEach(VideoRecordingFullscreenDisplayMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                        .settingsSearchTarget("recording.screenSource")

                    if video.recordingPreferences.fullscreenDisplayMode == .selectedDisplay {
                        Picker("Selected Display", selection: selectedRecordingDisplayIDBinding) {
                            ForEach(availableDisplayOptions(preferredID: video.recordingPreferences.selectedFullscreenDisplayID)) { option in
                                Text(option.name).tag(Optional(option.id))
                            }
                        }
                            .settingsSearchTarget("recording.selectedDisplay")
                    }

                    Toggle("Record System Audio", isOn: videoPreferenceBinding(\.recordsSystemAudio))
                        .settingsSearchTarget("recording.audio")
                    Toggle("Record Microphone", isOn: videoPreferenceBinding(\.recordsMicrophone))
                        .settingsSearchTarget("recording.microphone")
                    Toggle("Show Cursor", isOn: videoPreferenceBinding(\.showsCursor))
                        .settingsSearchTarget("recording.cursor")
                    Toggle("Show Mouse Clicks", isOn: videoPreferenceBinding(\.showsMouseClicks))
                        .settingsSearchTarget("recording.clicks")
                    if capabilities.isEnabled(.videoShortcutCapture) {
                        Toggle("Record Keyboard Shortcuts", isOn: Binding(get: {
                            video.recordingPreferences.recordsKeyboardShortcuts == true
                        }, set: { enabled in
                            videoPreferenceBinding(\.recordsKeyboardShortcuts).wrappedValue = enabled
                        }))
                            .settingsSearchTarget("recording.keyboard")
                        SettingsHelpText("Cursor and click appearance can be changed after recording. Optional keyboard shortcuts require existing Accessibility access and record shortcut names only, never typed text or passwords.")
                        if video.recordingPreferences.recordsKeyboardShortcuts == true, !permissions.permissionStatus.hasAccessibility {
                            HStack(alignment: .firstTextBaseline) {
                                Label("Set up Accessibility to record shortcuts.", systemImage: "lock")
                                Spacer()
                                Button("Set Up") { permissions.requestAccessibilityAccess() }
                                    .disabled(permissions.activePermissionRequest != nil)
                            }
                        }
                    }

                    SettingsHelpText("Microphone and system audio remain optional. macOS asks when a recording uses them. Review Microphone access in Settings > Privacy > Permissions; ordinary Video does not require Accessibility.")
                    SettingsHelpText("Choose Export in the video editor for MP4 quality or file-size limits, or short GIF/APNG loops. Trims and effects are included.")
                }
            }
    }

    private var guideSettings: some View {
        SettingsTabContainer(
                    title: "Guide",
                    summary: "Choose how actions become polished, private, editable instructions."
                ) {
                Section("Capture") {
                    Toggle("Keep Full-Motion Source Video", isOn: guideCapturePreferenceBinding(\.sourceVideoEnabled))
                        .settingsSearchTarget("guide.sourceVideo")
                    Picker("Source Frame Rate", selection: guideCapturePreferenceBinding(\.framesPerSecond)) {
                        Text("15 fps").tag(15)
                        Text("30 fps · Balanced").tag(30)
                        Text("60 fps").tag(60)
                    }
                        .settingsSearchTarget("guide.frameRate")
                    Toggle("Record System Audio", isOn: guideCapturePreferenceBinding(\.capturesSystemAudio))
                        .settingsSearchTarget("guide.audio")
                    Toggle("Record Microphone", isOn: guideCapturePreferenceBinding(\.capturesMicrophone))
                        .settingsSearchTarget("guide.microphone")
                    SettingsHelpText("Source video is on by default so Full Motion and Action Highlights remain available. Turn it off when you only need PDF, animated, image, ZIP, or slideshow output.")
                }

                Section("Steps & Privacy") {
                    Toggle("Create Captions Automatically", isOn: guideCapturePreferenceBinding(\.automaticCaptions))
                        .settingsSearchTarget("guide.captions")
                    Toggle("Refine Captions On Device", isOn: guideCapturePreferenceBinding(\.aiCaptionRefinement))
                        .settingsSearchTarget("guide.refineCaptions")
                    Toggle("Mask Secure Fields", isOn: guideCapturePreferenceBinding(\.masksSecureFields))
                        .settingsSearchTarget("guide.secureFields")
                    Toggle("Show Cursor in Still Steps", isOn: guideCapturePreferenceBinding(\.showsCursorInSteps))
                        .settingsSearchTarget("guide.cursor")
                    Toggle("Hide Desktop Icons", isOn: guideCapturePreferenceBinding(\.hidesDesktopIcons))
                        .settingsSearchTarget("guide.desktopIcons")
                    Toggle("Include Menu Bar in Screen Guides", isOn: guideCapturePreferenceBinding(\.menuBarIncludedForDisplays))
                        .settingsSearchTarget("guide.menuBar")
                    SettingsHelpText("Private Guide follows Private Capture: it skips Snip History, OCR indexing, diagnostics content, and AI refinement. Screen images and metadata never leave this Mac.")
                }

                Section("Capture HUD") {
                    Picker("Corner", selection: guideCapturePreferenceBinding(\.hudCorner)) {
                        Text("Top Right").tag("topRight")
                        Text("Top Left").tag("topLeft")
                        Text("Bottom Right").tag("bottomRight")
                        Text("Bottom Left").tag("bottomLeft")
                    }
                        .settingsSearchTarget("guide.hudCorner")
                    Toggle("Show Recent Step Previews", isOn: guideCapturePreferenceBinding(\.hudPreviewsEnabled))
                        .settingsSearchTarget("guide.stepPreviews")
                }

                Section("Default Brand Profile") {
                    TextField("Organization", text: guideThemeBinding(\.organizationName))
                        .settingsSearchTarget("guide.organization")
                    HStack {
                        Button(guide.defaultLogoImage == nil ? "Choose Logo…" : "Replace Logo…") {
                            isImportingGuideLogo = true
                        }
                        if guide.defaultLogoImage != nil {
                            Button("Remove Logo", role: .destructive) { guide.setDefaultLogo(nil) }
                        }
                    }
                    TextField("Copyright / footer", text: guideThemeBinding(\.footer))
                        .settingsSearchTarget("guide.footer")
                    Text("Legal statement").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: guideOptionalThemeStringBinding(\.legalStatement))
                        .settingsSearchTarget("guide.legal")
                        .frame(minHeight: 72)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
                    SettingsHelpText("This profile is copied into every new Guide and travels with the saved .sssguide document. Existing Guides keep their own branding. Use the Guide editor's Use as Default button to replace this profile from a finished design.")
                }

                Section("Default Design & Export") {
                    TextField("Theme Name", text: guideThemeBinding(\.name))
                        .settingsSearchTarget("guide.themeName")
                    HStack {
                        Button("Save Theme") { guide.saveTheme(guide.theme) }
                            .settingsSearchTarget("guide.saveTheme")
                        if !guide.savedThemes.isEmpty {
                            Menu("Saved Themes") {
                                ForEach(guide.savedThemes) { theme in
                                    Button(theme.name) { guide.applySavedTheme(theme.id) }
                                }
                                Divider()
                                Menu("Delete Theme") {
                                    ForEach(guide.savedThemes) { theme in
                                        Button(theme.name, role: .destructive) { guide.deleteSavedTheme(theme.id) }
                                    }
                                }
                            }
                        }
                    }
                    Picker("Appearance", selection: guideThemeBinding(\.appearance)) {
                        ForEach(GuideAppearance.allCases) { appearance in
                            Text(appearance.rawValue.capitalized).tag(appearance)
                        }
                    }
                        .settingsSearchTarget("guide.appearance")
                    Stepper("Arrow Width: \(guide.theme.markerLineWidth, specifier: "%.0f") pt", value: guideThemeBinding(\.markerLineWidth), in: 1...12)
                        .settingsSearchTarget("guide.arrowWidth")
                    Stepper("Arrow Length: \(guide.theme.markerLength, specifier: "%.0f") pt", value: guideThemeBinding(\.markerLength), in: 24...240)
                        .settingsSearchTarget("guide.arrowLength")
                    Toggle("PDF", isOn: guideExportFormatBinding(.pdf))
                        .settingsSearchTarget("guide.pdf")
                    Toggle("GIF", isOn: guideExportFormatBinding(.gif))
                        .settingsSearchTarget("guide.gif")
                    Toggle("APNG", isOn: guideExportFormatBinding(.apng))
                        .settingsSearchTarget("guide.apng")
                    Toggle("Full Motion MP4", isOn: guideExportFormatBinding(.fullMotionMP4))
                        .settingsSearchTarget("guide.fullMotion")
                    Toggle("Action Highlights MP4", isOn: guideExportFormatBinding(.highlightMP4))
                        .settingsSearchTarget("guide.highlights")
                    Toggle("Step Slideshow MP4", isOn: guideExportFormatBinding(.slideshowMP4))
                        .settingsSearchTarget("guide.slideshow")
                    Toggle("Step Images", isOn: guideExportFormatBinding(.stepImages))
                        .settingsSearchTarget("guide.images")
                    Toggle("ZIP", isOn: guideExportFormatBinding(.zip))
                        .settingsSearchTarget("guide.zip")
                    Picker("PDF Paper", selection: guideExportSettingsBinding(\.pdfPaper)) {
                        Text("Automatic").tag(GuidePDFPaper.automatic)
                        Text("US Letter").tag(GuidePDFPaper.letter)
                        Text("A4").tag(GuidePDFPaper.a4)
                    }
                        .settingsSearchTarget("guide.pdfPaper")
                    Picker("PDF Orientation", selection: guideExportSettingsBinding(\.pdfOrientation)) {
                        Text("Portrait").tag(GuidePDFOrientation.portrait)
                        Text("Landscape").tag(GuidePDFOrientation.landscape)
                    }
                        .settingsSearchTarget("guide.pdfOrientation")
                    Picker("PDF Quality", selection: guideExportSettingsBinding(\.pdfDPI)) {
                        Text("Compact · 144 dpi").tag(144)
                        Text("Standard · 216 dpi").tag(216)
                        Text("Print · 300 dpi").tag(300)
                    }
                        .settingsSearchTarget("guide.pdfQuality")
                    Picker("Step Image Format", selection: guideExportSettingsBinding(\.stepImageFormat)) {
                        Text("PNG").tag(GuideStepImageFormat.png)
                        Text("JPEG").tag(GuideStepImageFormat.jpeg)
                    }
                        .settingsSearchTarget("guide.imageFormat")
                    TextField("File Name", text: guideExportSettingsBinding(\.filenameTemplate))
                        .settingsSearchTarget("guide.filename")
                }
                }
    }

    private var librarySettings: some View {
        SettingsTabContainer(
                title: WorkflowVocabulary.Library.snipLibrary,
                summary: "Manage Snip History storage, deleted snips, and Clipboard History in one place."
            ) {
                Picker("Snip Library Page", selection: $lifecycle.selectedLibrarySettingsSection) {
                    ForEach(LibrarySettingsSection.allCases) { section in
                        Text(section.title).tag(section)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.library.section")

                if lifecycle.selectedLibrarySettingsSection == .snips {
                    Section(WorkflowVocabulary.Library.historyStorage) {
                    SettingsHelpText("Snip History stays local to this Mac. It stores editable .sss checkpoints, previews, searchable annotation text, and background OCR text unless Private Capture is enabled.")

                    if let issue = archive.folderAccessError {
                        Label("Snip History Folder Needs Access", systemImage: "folder.badge.questionmark")
                            .font(.headline)
                        Text(issue.localizedDescription)
                        SettingsHelpText("New snips are kept in the default location until folder access is restored. Existing history has not been moved or deleted.")
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Location")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(archive.archiveLocationDescription)
                            .font(.footnote)
                            .textSelection(.enabled)
                    }

                    HStack {
                        Button("Choose Location…", action: archive.chooseArchiveLocation)
                            .settingsSearchTarget("library.snipLocation")

                        Button("Use Default Location", action: archive.resetArchiveLocationToDefault)
                            .disabled(archive.usesDefaultArchiveLocation)

                        Button("Reveal in Finder", action: archive.openArchiveLocationInFinder)
                    }

                    Stepper(value: Binding(get: {
                        archive.maximumSizeMB
                    }, set: { value in
                        archive.updateArchiveMaximumSizeMB(value)
                    }), in: ArchiveWorkflowConstants.minimumMaximumSizeMB...10_240, step: 100) {
                        Text("Maximum Snip History Size: \(archive.maximumSizeMB) MB")
                    }
                        .settingsSearchTarget("library.snipLimit")

                    HStack {
                        Text("Current Size")
                        Spacer(minLength: 12)
                        Text(archive.archiveSizeLabel)
                            .foregroundStyle(.secondary)
                    }

                    Button("Permanently Delete Snip History and Empty Recycle Bin", role: .destructive) {
                        Task { @MainActor in
                            guard await guide.prepareForConflictingAction(
                                named:
                                    "permanently deleting Snip History and emptying the Recycle Bin"
                            ) else { return }
                            isShowingClearSnipHistoryConfirmation = true
                        }
                    }
                        .settingsSearchTarget("library.deleteSnips")

                    SettingsHelpText("\(AppBranding.displayName) periodically trims the oldest Snip History checkpoints until storage is back under the configured limit.")
                }

                    Section(WorkflowVocabulary.Library.recycleBin) {
                    Stepper(value: Binding(get: {
                        archive.recycleBinRetentionDays
                    }, set: { value in
                        archive.updateRecycleBinRetentionDays(value)
                    }), in: ArchiveWorkflowConstants.minimumRecycleBinRetentionDays...ArchiveWorkflowConstants.maximumRecycleBinRetentionDays, step: 1) {
                        Text("Empty Deleted Snips After: \(archive.recycleBinRetentionDays) day\(archive.recycleBinRetentionDays == 1 ? "" : "s")")
                    }
                        .settingsSearchTarget("library.snipRetention")

                    HStack {
                        Text("Deleted Items")
                        Spacer(minLength: 12)
                        Text(recycleBinItemCountLabel)
                            .foregroundStyle(.secondary)
                    }

                    Button("Empty Recycle Bin", role: .destructive, action: documents.requestEmptyRecycleBin)
                        .settingsSearchTarget("library.emptyBin")
                        .disabled(documents.recycleBinEntries.isEmpty)

                    SettingsHelpText("Deleted snips move to the Recycle Bin first. The scheduled cleanup permanently removes items after the configured retention period; the default is 30 days. Choose from 1 to 180 days.")
                    }
                } else {
                    Section("Clipboard History") {
                    Toggle("Enable Clipboard History", isOn: Binding(get: {
                        clipboard.preferences.isEnabled
                    }, set: { value in
                        clipboard.updateClipboardHistoryEnabled(value)
                    }))
                        .settingsSearchTarget("library.clipboardEnabled")

                    SettingsHelpText("Optional and off by default. Turning this on begins monitoring supported copied content and loads or creates an encrypted local history whose key is protected by Keychain. macOS may ask you to allow Keychain access.")

                    Stepper(value: Binding(get: {
                        clipboard.preferences.maxItemCount
                    }, set: { value in
                        clipboard.updateClipboardMaxItemCount(value)
                    }), in: 10...1_000, step: 10) {
                        Text("Maximum Unpinned Items: \(clipboard.preferences.maxItemCount)")
                    }
                        .settingsSearchTarget("library.clipboardItems")

                    Stepper(value: Binding(get: {
                        clipboard.preferences.maxStorageMB
                    }, set: { value in
                        clipboard.updateClipboardMaxStorageMB(value)
                    }), in: 25...5_120, step: 25) {
                        Text("History Storage Target: \(clipboard.preferences.maxStorageMB) MB (Pinned Kept)")
                    }
                        .settingsSearchTarget("library.clipboardStorage")

                    Stepper(value: Binding(get: {
                        clipboard.preferences.maxItemSizeMB
                    }, set: { value in
                        clipboard.updateClipboardMaxItemSizeMB(value)
                    }), in: 1...250, step: 5) {
                        Text("Maximum Item Size: \(clipboard.preferences.maxItemSizeMB) MB")
                    }
                        .settingsSearchTarget("library.clipboardItemSize")

                    Picker("Delete Unpinned Items", selection: Binding(get: {
                        clipboard.preferences.retentionDays
                    }, set: { value in
                        clipboard.updateClipboardRetentionDays(value)
                    })) {
                        Text("Never").tag(0)
                        Text("After 1 Day").tag(1)
                        Text("After 7 Days").tag(7)
                        Text("After 30 Days").tag(30)
                        Text("After 90 Days").tag(90)
                    }
                        .settingsSearchTarget("library.clipboardRetention")

                    Toggle("Add Screenshots That Were Not Copied", isOn: Binding(get: {
                        clipboard.preferences.recordsUncopiedSnips
                    }, set: { value in
                        clipboard.updateRecordsUncopiedSnips(value)
                    }))
                        .settingsSearchTarget("library.uncopiedSnips")
                    .disabled(!clipboard.preferences.isEnabled)

                    HStack {
                        Text(
                            clipboard.isClipboardMonitoringPaused
                                ? WorkflowVocabulary.Status.clipboardMonitoringPaused
                                : WorkflowVocabulary.Status.clipboardMonitoring
                        )
                        Spacer(minLength: 12)
                        if clipboard.isClipboardMonitoringPaused {
                            Button("Resume Monitoring", action: clipboard.resumeClipboardMonitoring)
                        } else {
                            Menu("Pause Monitoring") {
                                Button("5 Minutes") { clipboard.pauseClipboardMonitoring(for: 5 * 60) }
                                Button("1 Hour") { clipboard.pauseClipboardMonitoring(for: 60 * 60) }
                                Button("Until Restart") { clipboard.pauseClipboardMonitoring(for: nil) }
                            }
                            .disabled(!clipboard.preferences.isEnabled)
                        }
                    }

                    HStack {
                        Text("Saved Items")
                        Spacer(minLength: 12)
                        Text("\(clipboard.clipboardHistoryItems.count)")
                            .foregroundStyle(.secondary)
                    }

                    Button("Permanently Delete Clipboard History", role: .destructive) {
                        isShowingClearClipboardConfirmation = true
                    }
                        .settingsSearchTarget("library.deleteClipboard")
                        .disabled(clipboard.clipboardHistoryItems.isEmpty)

                    if let recoveryMessage = clipboard.historyStore.recoveryMessage {
                        Label(recoveryMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }

                    SettingsHelpText("When enabled, clipboard history stays encrypted on this Mac with a key protected by Keychain. Turning it off stops monitoring and unloads decrypted history and cached previews while preserving the encrypted history unless you permanently delete it. The history and its key are not loaded on the next launch. Private Capture always stays out of clipboard history.")
                }

                    Section("Ignored Apps") {
                    SettingsHelpText("\(AppBranding.displayName) skips concealed and transient clipboard types and ignores Apple Passwords plus common password managers by default.")

                    HStack(spacing: 10) {
                        Menu("Ignore Running App") {
                            if clipboard.clipboardRunningAppIgnoreCandidates.isEmpty {
                                Text("No available running apps")
                            } else {
                                ForEach(clipboard.clipboardRunningAppIgnoreCandidates) { app in
                                    Button(app.name) {
                                        clipboard.addIgnoredClipboardApp(app)
                                    }
                                }
                            }
                        }
                            .settingsSearchTarget("library.ignoreApps")

                        Button("Choose App...", action: clipboard.chooseIgnoredClipboardApp)
                            .settingsSearchTarget("library.chooseIgnoredApp")
                    }

                    if !clipboard.clipboardRecentSourceAppIgnoreCandidates.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Recent Sources")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)

                            ForEach(clipboard.clipboardRecentSourceAppIgnoreCandidates.prefix(5)) { app in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(app.name)
                                        Text(app.match)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }

                                    Spacer(minLength: 12)

                                    Button("Ignore") {
                                        clipboard.addIgnoredClipboardApp(app)
                                    }
                                }
                            }
                        }
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Ignored")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)

                        ForEach(clipboard.preferences.ignoredApps) { app in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(app.name)
                                    Text(app.match)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                Spacer(minLength: 12)

                                Button("Remove") {
                                    clipboard.removeIgnoredClipboardApp(app)
                                }
                            }
                        }
                    }

                    Button("Restore Default Ignored Apps", action: clipboard.resetIgnoredClipboardApps)
                    }
                }
            }
    }

    private var privacySettings: some View {
        SettingsTabContainer(
                title: "Privacy",
                summary: "Private Capture, permissions, and diagnostics."
            ) {
                Section("Private Capture") {
                    Toggle("Private Capture", isOn: privateCaptureBinding)
                        .settingsSearchTarget("privacy.private")
                        .disabled(!capture.canChangePrivateCapture)

                    SettingsHelpText("Private Capture keeps the current capture out of Snip History, Recent Snips, the Recycle Bin, Clipboard History, and background OCR indexing. You can still explicitly save or export the result. The setting is locked while a capture or recording is active so the in-progress capture uses the privacy choice it started with.")
                }

                Section("Permissions") {
                    if let message = permissions.screenRecordingVerificationMessage {
                        Label(message, systemImage: "exclamationmark.circle")
                    }
                    PermissionStatusRow(requirement: .screenRecording, permissions: permissions)
                        .settingsSearchTarget("privacy.screenRecording")
                    ForEach(permissions.availableMediaPermissions) { kind in
                        MediaPermissionStatusRow(kind: kind, permissions: permissions)
                            .settingsSearchTarget("privacy.\(kind.rawValue)")
                    }
                    LabeledContent("Clipboard Access", value: clipboard.monitor.accessPolicy.title)
                        .settingsSearchTarget("privacy.clipboard")
                    if clipboard.needsClipboardAccess {
                        ClipboardAccessNotice(clipboard: clipboard)
                    }
                    SettingsHelpText("Clipboard History is optional. macOS may ask separately before it can read copied content in the background.")
                    if let guide = permissions.permissionSetupGuide {
                        PermissionSetupView(permissions: permissions, guide: guide)
                    }
                    if shouldShowAccessibilityPermissionDiagnostics {
                        PermissionStatusRow(requirement: .accessibility, permissions: permissions)
                            .settingsSearchTarget("privacy.accessibility")
                    }

                    Button("Export Diagnostics…") {
                        SupportDiagnosticsExporter.export(
                            snapshot: supportDiagnosticsSnapshot,
                            clock: clock
                        ) { error in
                            lifecycle.errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        }
                    }
                        .settingsSearchTarget("privacy.diagnostics")

                    SettingsHelpText(
                        shouldShowAccessibilityPermissionDiagnostics
                            ? accessibilityPermissionDiagnosticsDetail
                            : "Screen Recording is the only privacy permission required for screenshot pixels, live window thumbnails, and screen recording in this build. Diagnostics export sanitized app, permission, display, storage, and status details without screenshots, clipboard contents, OCR text, annotations, or document data."
                    )
                }

            }
    }

    private var recycleBinItemCountLabel: String {
        let count = documents.recycleBinEntries.count
        return count >= DocumentWorkflowConstants.recycleBinLimit
            ? "\(count)+"
            : "\(count)"
    }

    private var supportDiagnosticsSnapshot: SupportDiagnosticsSnapshot {
        SupportDiagnosticsSnapshot.make(
            capabilities: capabilities,
            permissions: capture.dependencies.systemServices.permissions,
            systemServices: capture.dependencies.systemServices,
            lifecycle: lifecycle,
            permissionWorkflow: permissions,
            capture: capture,
            documents: documents,
            clipboard: clipboard,
            video: video,
            guide: guide,
            archive: archive
        )
    }

    private var shouldShowAccessibilityPermissionDiagnostics: Bool {
        PermissionSettingsAvailability.showsAccessibility(
            capabilities: capabilities,
            uiMapEnabled: capture.uiMapEnabled,
            recordsKeyboardShortcuts: video.recordingPreferences.recordsKeyboardShortcuts == true
        )
    }

    private var accessibilityPermissionDiagnosticsDetail: String {
        var workflows: [String] = []
        if capabilities.isEnabled(.automaticScrollingCapture) { workflows.append("Auto Scroll") }
        if capabilities.isEnabled(.guideCapture) { workflows.append("Guide capture") }
        if capabilities.isEnabled(.uiMap), capture.uiMapEnabled { workflows.append("Window UI Map") }
        let workflowDetail = workflows.isEmpty ? "" : "Accessibility is required for \(ListFormatter.localizedString(byJoining: workflows)). "
        let shortcutDetail = capabilities.isEnabled(.videoShortcutCapture)
            ? "Optional keyboard-shortcut recording uses Accessibility. " : ""
        return workflowDetail + shortcutDetail
            + "Region and Screen capture, editor OCR, export, and annotation tools do not depend on Accessibility. Diagnostics export sanitized app, permission, display, storage, and status details without screenshots, clipboard contents, OCR text, annotations, or document data."
    }

    private var canResetPreferencesToDefaults: Bool {
        !capture.isWorking
            && !capture.isShowingWindowPicker
            && !video.blocksNewCapture
            && !guide.isActive
            && !capture.isConnectedDeviceSessionActive
    }

    private func automationBinding<Value>(_ keyPath: WritableKeyPath<CaptureAutomationPreferences, Value>) -> Binding<Value> {
        Binding(
            get: { capture.automationPreferences[keyPath: keyPath] },
            set: { newValue in
                var preferences = capture.automationPreferences
                preferences[keyPath: keyPath] = newValue
                capture.automationPreferences = preferences
            }
        )
    }

    private func guideCapturePreferenceBinding<Value>(_ keyPath: WritableKeyPath<GuideCapturePreferences, Value>) -> Binding<Value> {
        Binding(
            get: { guide.capturePreferences[keyPath: keyPath] },
            set: { value in
                var preferences = guide.capturePreferences
                preferences[keyPath: keyPath] = value
                guide.capturePreferences = preferences
            }
        )
    }

    private func guideThemeBinding<Value>(_ keyPath: WritableKeyPath<GuideTheme, Value>) -> Binding<Value> {
        Binding(
            get: { guide.theme[keyPath: keyPath] },
            set: { value in
                var theme = guide.theme
                theme[keyPath: keyPath] = value
                guide.theme = theme
            }
        )
    }

    private func guideOptionalThemeStringBinding(_ keyPath: WritableKeyPath<GuideTheme, String?>) -> Binding<String> {
        Binding(
            get: { guide.theme[keyPath: keyPath] ?? "" },
            set: { value in
                var theme = guide.theme
                theme[keyPath: keyPath] = value.isEmpty ? nil : value
                guide.theme = theme
            }
        )
    }

    private func guideExportSettingsBinding<Value>(_ keyPath: WritableKeyPath<GuideExportSettings, Value>) -> Binding<Value> {
        Binding(
            get: { guide.exportSettings[keyPath: keyPath] },
            set: { value in
                var settings = guide.exportSettings
                settings[keyPath: keyPath] = value
                guide.exportSettings = settings
            }
        )
    }

    private func guideExportFormatBinding(_ format: GuideExportFormat) -> Binding<Bool> {
        Binding(
            get: { guide.exportSettings.formats.contains(format) },
            set: { enabled in
                var settings = guide.exportSettings
                if enabled { settings.formats.insert(format) }
                else { settings.formats.remove(format) }
                guide.exportSettings = settings
            }
        )
    }

    private func automationHotKeyBinding(for action: GlobalHotKeyAction) -> Binding<GlobalHotKeyKey> {
        Binding(
            get: { capture.automationPreferences.key(for: action) },
            set: { newKey in
                var preferences = capture.automationPreferences
                preferences.setKey(newKey, for: action)
                capture.automationPreferences = preferences
            }
        )
    }

    private var availableGlobalHotKeyActions: [GlobalHotKeyAction] {
        GlobalHotKeyAction.availableActions(for: capabilities)
    }

    private func capturePresetRow(_ preset: CapturePreset) -> some View {
        let index = capture.capturePresets.firstIndex(where: { $0.id == preset.id }) ?? 0

        return HStack(alignment: .top, spacing: 8) {
            CapturePresetBadge(preset: preset, size: 32)

            VStack(alignment: .leading, spacing: 4) {
                TextField("Preset name", text: capturePresetNameBinding(for: preset.id))
                    .textFieldStyle(.roundedBorder)

                Text("\(preset.targetLabel) • \(preset.outcome.label)\(preset.lastRunAt.map { " • Last run \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "")")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("Outcome", selection: capturePresetOutcomeBinding(for: preset.id)) {
                    ForEach(CapturePresetOutcome.allCases) { outcome in
                        Text(outcome.label).tag(outcome)
                    }
                }
                .labelsHidden()

                HStack {
                    Menu("Icon: \(preset.symbolName ?? "Default")") {
                        Button("Default") { capture.updateCapturePresetAppearance(id: preset.id, symbolName: nil, tint: preset.tint) }
                        ForEach(["camera.viewfinder", "macwindow", "doc.text", "ladybug", "star"], id: \.self) { symbol in
                            Button { capture.updateCapturePresetAppearance(id: preset.id, symbolName: symbol, tint: preset.tint) } label: {
                                Label {
                                    Text(symbol)
                                } icon: {
                                    CapturePresetBadge(symbolName: symbol, tint: preset.tint, size: 18)
                                }
                            }
                        }
                    }
                    Picker("Color", selection: capturePresetTintBinding(for: preset.id)) {
                        ForEach(CapturePresetTint.allCases) { tint in
                            CapturePresetTintLabel(tint: tint, symbolName: preset.symbolName)
                                .tag(tint)
                        }
                    }
                    Menu("Shortcut: \(preset.hotKey.map { "⌘⇧\($0.label)" } ?? "None")") {
                        Button("No Shortcut") { capture.updateCapturePresetHotKey(id: preset.id, hotKey: nil) }
                        ForEach(GlobalHotKeyKey.allCases) { key in
                            Button("⌘⇧\(key.label)") { capture.updateCapturePresetHotKey(id: preset.id, hotKey: key) }
                        }
                    }
                }
                .labelsHidden()

                if preset.outcome == .exportToFolder {
                    Menu(preset.exportDestination.map { "\($0.format.label) → \($0.folderURL.lastPathComponent)" } ?? "Choose export folder") {
                        ForEach(ImageExportFormat.allCases) { format in
                            Button("Choose \(format.label) Folder…") {
                                capture.chooseCapturePresetExportDestination(id: preset.id, format: format)
                            }
                        }
                    }
                    .font(.caption)
                }
            }

            Spacer(minLength: 8)

            Button {
                capture.capturePreset(preset)
            } label: {
                Image(systemName: "play.fill")
            }
            .help("Run this workflow.")

            Button {
                capture.toggleCapturePresetFavorite(id: preset.id)
            } label: {
                Image(systemName: preset.isFavorite ? "star.fill" : "star")
            }
            .help(preset.isFavorite ? "Remove from favorites." : "Add to favorites.")

            Button {
                capture.moveCapturePreset(id: preset.id, offset: -1)
            } label: {
                Image(systemName: "arrow.up")
            }
            .help("Move preset up.")
            .disabled(index == 0)

            Button {
                capture.moveCapturePreset(id: preset.id, offset: 1)
            } label: {
                Image(systemName: "arrow.down")
            }
            .help("Move preset down.")
            .disabled(index >= capture.capturePresets.count - 1)

            Button(role: .destructive) {
                capture.deleteCapturePreset(id: preset.id)
            } label: {
                Image(systemName: "trash")
            }
            .help("Delete preset.")
        }
    }

    private func capturePresetNameBinding(for id: CapturePreset.ID) -> Binding<String> {
        Binding(
            get: {
                capture.capturePresets.first(where: { $0.id == id })?.name ?? ""
            },
            set: { newValue in
                capture.renameCapturePreset(id: id, to: newValue)
            }
        )
    }

    private func capturePresetOutcomeBinding(for id: CapturePreset.ID) -> Binding<CapturePresetOutcome> {
        Binding(
            get: { capture.capturePresets.first(where: { $0.id == id })?.outcome ?? .openInEditor },
            set: { capture.updateCapturePresetOutcome(id: id, outcome: $0) }
        )
    }

    private func capturePresetTintBinding(for id: CapturePreset.ID) -> Binding<CapturePresetTint> {
        Binding(
            get: { capture.capturePresets.first(where: { $0.id == id })?.tint ?? .blue },
            set: { tint in
                let symbol = capture.capturePresets.first(where: { $0.id == id })?.symbolName
                capture.updateCapturePresetAppearance(id: id, symbolName: symbol, tint: tint)
            }
        )
    }

    private var regionCaptureCommitModeBinding: Binding<RegionCaptureCommitMode> {
        Binding(
            get: { capture.regionCapturePreferences.commitMode },
            set: { newValue in
                var preferences = capture.regionCapturePreferences
                preferences.commitMode = newValue
                capture.regionCapturePreferences = preferences
            }
        )
    }

    private var privateCaptureBinding: Binding<Bool> {
        Binding(
            get: { capture.privateCaptureEnabled },
            set: { newValue in
                capture.updatePrivateCaptureEnabled(newValue)
            }
        )
    }

    private var uiMapBinding: Binding<Bool> {
        Binding(
            get: { capture.uiMapEnabled },
            set: { newValue in
                capture.updateUIMapEnabled(newValue)
            }
        )
    }

    private func uiMapPinnedOverlayDefaultsBinding(_ keyPath: WritableKeyPath<UIMapOverlayOptions, Bool>) -> Binding<Bool> {
        Binding(
            get: { documents.uiMapPinnedOverlayDefaults[keyPath: keyPath] },
            set: { newValue in
                var options = documents.uiMapPinnedOverlayDefaults
                options[keyPath: keyPath] = newValue
                documents.uiMapPinnedOverlayDefaults = options
            }
        )
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { lifecycle.launchAtLoginStatus.prefersEnabledToggle },
            set: { newValue in
                let result = lifecycle.updateLaunchAtLoginEnabled(newValue)

                if case let .failed(message) = result {
                    launchAtLoginErrorMessage = message
                }
            }
        )
    }

    private var quickControlsStartupBinding: Binding<Bool> {
        Binding(
            get: { quickControls.showsOnAppLaunch },
            set: { quickControls.setShowsOnAppLaunch($0) }
        )
    }

    private var launchAtLoginStatusColor: Color {
        switch lifecycle.launchAtLoginStatus {
        case .disabled:
            return .secondary
        case .enabled:
            return .green
        case .requiresApproval:
            return .orange
        case .unavailable:
            return .red
        }
    }

    private func videoPreferenceBinding<Value>(_ keyPath: WritableKeyPath<VideoRecordingPreferences, Value>) -> Binding<Value> {
        Binding(
            get: { video.recordingPreferences[keyPath: keyPath] },
            set: { newValue in
                var preferences = video.recordingPreferences
                preferences[keyPath: keyPath] = newValue
                video.recordingPreferences = preferences
            }
        )
    }

    private func screenRulerBinding<Value>(_ keyPath: WritableKeyPath<ScreenRulerPreferences, Value>) -> Binding<Value> {
        Binding(
            get: { tools.screenRulerPreferences[keyPath: keyPath] },
            set: { newValue in
                var preferences = tools.screenRulerPreferences
                preferences[keyPath: keyPath] = newValue
                tools.screenRulerPreferences = preferences
            }
        )
    }

    private func screenInspectorBinding<Value>(_ keyPath: WritableKeyPath<ScreenInspectorPreferences, Value>) -> Binding<Value> {
        Binding(
            get: { tools.screenInspectorPreferences[keyPath: keyPath] },
            set: { newValue in
                var preferences = tools.screenInspectorPreferences
                preferences[keyPath: keyPath] = newValue
                tools.screenInspectorPreferences = preferences
            }
        )
    }

    private var screenRulerOpacityBinding: Binding<Double> {
        Binding(
            get: { tools.screenRulerPreferences.opacity },
            set: { newValue in
                var preferences = tools.screenRulerPreferences
                preferences.opacity = newValue
                tools.screenRulerPreferences = preferences
            }
        )
    }

    private var screenRulerTickSpacingBinding: Binding<Double> {
        Binding(
            get: { Double(tools.screenRulerPreferences.tickSpacing) },
            set: { newValue in
                var preferences = tools.screenRulerPreferences
                preferences.tickSpacing = CGFloat(newValue)
                tools.screenRulerPreferences = preferences
            }
        )
    }

    private var screenRulerMajorTickBinding: Binding<Int> {
        Binding(
            get: { tools.screenRulerPreferences.majorTickEvery },
            set: { newValue in
                var preferences = tools.screenRulerPreferences
                preferences.majorTickEvery = newValue
                tools.screenRulerPreferences = preferences
            }
        )
    }

    private var cropOutsideOverlayAlphaBinding: Binding<Double> {
        Binding(
            get: { Double(documents.editorCropOutsideOverlayAlpha) },
            set: { newValue in
                documents.updateEditorCropOutsideOverlayAlpha(CGFloat(newValue))
            }
        )
    }

    private var outOfCapturePatternEnabledBinding: Binding<Bool> {
        Binding(
            get: { documents.editorOutOfCapturePatternSettings.isEnabled },
            set: { newValue in
                var settings = documents.editorOutOfCapturePatternSettings
                settings.isEnabled = newValue
                documents.updateEditorOutOfCapturePatternSettings(settings)
            }
        )
    }

    private var outOfCapturePatternSpacingBinding: Binding<Double> {
        Binding(
            get: { Double(documents.editorOutOfCapturePatternSettings.spacing) },
            set: { newValue in
                var settings = documents.editorOutOfCapturePatternSettings
                settings.spacing = CGFloat(newValue)
                documents.updateEditorOutOfCapturePatternSettings(settings)
            }
        )
    }

    private var outOfCapturePatternLineOpacityBinding: Binding<Double> {
        Binding(
            get: { Double(documents.editorOutOfCapturePatternSettings.lineOpacity) },
            set: { newValue in
                var settings = documents.editorOutOfCapturePatternSettings
                settings.lineOpacity = CGFloat(newValue)
                documents.updateEditorOutOfCapturePatternSettings(settings)
            }
        )
    }

    private var outOfCapturePatternDotOpacityBinding: Binding<Double> {
        Binding(
            get: { Double(documents.editorOutOfCapturePatternSettings.dotOpacity) },
            set: { newValue in
                var settings = documents.editorOutOfCapturePatternSettings
                settings.dotOpacity = CGFloat(newValue)
                documents.updateEditorOutOfCapturePatternSettings(settings)
            }
        )
    }

    private var outOfCapturePatternDotDiameterBinding: Binding<Double> {
        Binding(
            get: { Double(documents.editorOutOfCapturePatternSettings.dotDiameter) },
            set: { newValue in
                var settings = documents.editorOutOfCapturePatternSettings
                settings.dotDiameter = CGFloat(newValue)
                documents.updateEditorOutOfCapturePatternSettings(settings)
            }
        )
    }

    private var screenshotJPEGQualityBinding: Binding<Double> {
        Binding(
            get: { Double(capture.screenshotJPEGQuality) },
            set: { capture.screenshotJPEGQuality = CGFloat($0) }
        )
    }

    private var selectedScreenshotDisplayIDBinding: Binding<UInt32?> {
        Binding(
            get: {
                let selectedID = capture.selectedScreenshotFullscreenDisplayID
                let options = availableDisplayOptions(preferredID: selectedID)
                if let selectedID,
                   options.contains(where: { $0.id == selectedID }) {
                    return selectedID
                }

                return options.first?.id
            },
            set: { newValue in
                capture.selectedScreenshotFullscreenDisplayID = newValue
            }
        )
    }

    private var selectedRecordingDisplayIDBinding: Binding<UInt32?> {
        Binding(
            get: {
                let selectedID = video.recordingPreferences.selectedFullscreenDisplayID
                let options = availableDisplayOptions(preferredID: selectedID)
                if let selectedID,
                   options.contains(where: { $0.id == selectedID }) {
                    return selectedID
                }

                return options.first?.id
            },
            set: { newValue in
                var preferences = video.recordingPreferences
                preferences.selectedFullscreenDisplayID = newValue
                video.recordingPreferences = preferences
            }
        )
    }

    private func availableDisplayOptions(preferredID: UInt32?) -> [DisplayOption] {
        let screens = NSScreen.screens
        let options = screens.enumerated().compactMap { entry -> DisplayOption? in
            let (index, screen) = entry
            guard let displayID = screen.gscDisplayID else {
                return nil
            }

            return DisplayOption(id: displayID, name: screen.gscDisplayName + " (Display \(index + 1))")
        }

        if let preferredID,
           !options.contains(where: { $0.id == preferredID }) {
            return [DisplayOption(id: preferredID, name: "Previously Selected Display")] + options
        }

        return options
    }
}

private struct DisplayOption: Identifiable {
    let id: UInt32
    let name: String
}

private struct ShortcutCatalogListView: View {
    let sections: [ShortcutCatalogSection]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 8) {
                    Text(section.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    ForEach(section.entries) { entry in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(entry.keys)
                                .font(.caption.monospaced())
                                .foregroundStyle(.primary)
                                .frame(minWidth: 148, alignment: .leading)

                            Text(AppBranding.branded(entry.action))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
}

private struct SettingsTabContainer<Content: View>: View {
    let title: String
    let summary: String
    @ViewBuilder var content: Content
    @Environment(\.settingsSearchNavigation) private var searchNavigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.title2.weight(.semibold))

                Text(summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)

            ScrollViewReader { proxy in
                Form {
                    content
                }
                .formStyle(.grouped)
                .task(id: searchNavigation?.id) {
                    guard let searchNavigation else { return }
                    // Let the chosen category and nested page lay out their rows.
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                        proxy.scrollTo(searchNavigation.targetID, anchor: .center)
                    }
                }
            }
        }
    }
}

private struct SettingsHelpText: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
    }
}

struct PermissionStatusRow: View {
    let requirement: CapturePermissionRequirement
    @ObservedObject var permissions: PermissionWorkflowModel

    private var hasAccess: Bool {
        permissions.permissionStatus.hasAccess(to: requirement)
    }

    var body: some View {
        HStack {
            Label(requirement.title, systemImage: requirement.systemImage)
            Spacer()
            Text(permissions.statusTitle(for: requirement))
                .foregroundStyle(hasAccess ? .green : .orange)
            Button(hasAccess ? "Manage" : permissions.activePermissionRequest == requirement ? "Open Settings" : "Set Up") {
                if hasAccess {
                    permissions.openPermissionSettings(requirement)
                } else if permissions.activePermissionRequest == requirement {
                    permissions.openPermissionSettings(requirement)
                } else {
                    permissions.requestPermission(requirement)
                }
            }
            .accessibilityIdentifier("permissions.\(requirement.id).action")
            .disabled(!hasAccess && permissions.activePermissionRequest != nil && permissions.activePermissionRequest != requirement)

            if !hasAccess {
                Button("Help") {
                    permissions.presentPermissionSetupGuide(for: requirement)
                }
            }
        }
    }
}
