import XCTest
@testable import SnipSnipSnip

final class ProjectVersionAlignmentTests: XCTestCase {
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    func testDebugIdentityIsIndependentAndShippingIdentityStaysStable() throws {
        let project = try String(contentsOf: repositoryRoot.appendingPathComponent("SnipSnipSnip.xcodeproj/project.pbxproj"), encoding: .utf8)
        for (target, suffix) in [("SnipSnipSnip", ""), ("SnipSnipSnipShareExtension", ".ShareExtension"), ("snipsnipsnipctl", ".CLI")] {
            XCTAssertEqual(Set(targetBuildSettingValues(named: "PRODUCT_BUNDLE_IDENTIFIER", targetName: target, in: project)),
                           Set(["com.oontz.SnipSnipSnip.Dev" + suffix, "com.oontz.SnipSnipSnip" + suffix]))
        }
        XCTAssertEqual(targetBuildSettingValues(named: "SNIP_URL_SCHEME", targetName: "SnipSnipSnip", in: project),
                       ["\"snipsnipsnip-dev\"", "snipsnipsnip"])
    }

    func testExplicitBuildNumberDefinitionsStaySynchronized() throws {
        let projectURL = repositoryRoot
            .appendingPathComponent("SnipSnipSnip.xcodeproj")
            .appendingPathComponent("project.pbxproj")
        let project = try String(contentsOf: projectURL, encoding: .utf8)

        let values = targetBuildSettingValues(
            named: "CURRENT_PROJECT_VERSION",
            targetName: "SnipSnipSnip",
            in: project
        )
        XCTAssertEqual(
            values.count,
            2,
            "Define the app target's Debug and Release build number in Xcode."
        )
        XCTAssertEqual(
            Set(values).count,
            1,
            "Keep the app target's Debug and Release build numbers synchronized in Xcode."
        )
    }

    func testShippedInfoPlistsUseSharedVersionBuildSettings() throws {
        let appInfo = try String(
            contentsOf: repositoryRoot.appendingPathComponent("SnipSnipSnip-Info.plist"),
            encoding: .utf8
        )
        let shareExtensionInfo = try String(
            contentsOf: repositoryRoot.appendingPathComponent("SnipSnipSnipShareExtension/Info.plist"),
            encoding: .utf8
        )
        let commandLineHelperInfo = try String(
            contentsOf: repositoryRoot.appendingPathComponent("SnipSnipSnipCLI/Info.plist"),
            encoding: .utf8
        )

        for plist in [appInfo, shareExtensionInfo, commandLineHelperInfo] {
            XCTAssertTrue(plist.contains("<key>CFBundleShortVersionString</key>\n\t<string>$(MARKETING_VERSION)</string>"))
            XCTAssertTrue(plist.contains("<key>CFBundleVersion</key>\n\t<string>$(CURRENT_PROJECT_VERSION)</string>"))
        }
    }

    func testFastlaneBuildNumberBumpsEveryExplicitXcodeSetting() throws {
        let fastfile = try String(
            contentsOf: repositoryRoot.appendingPathComponent("fastlane/Fastfile"),
            encoding: .utf8
        )

        XCTAssertFalse(
            fastfile.contains("increment_build_number("),
            "Fastlane's generic increment action creates target-level build-number overrides."
        )
        XCTAssertTrue(
            fastfile.contains("def set_shared_project_build_number!(build_number)")
        )
        XCTAssertTrue(
            fastfile.contains(#"candidate.name == TARGET"#),
            "Release automation must read the Xcode app target's build number first."
        )
        XCTAssertTrue(
            fastfile.contains(#"return Integer(explicit_values.first) unless explicit_values.empty?"#)
        )
        XCTAssertTrue(
            fastfile.contains(
                #"project_contents.gsub(setting_pattern)"#
            )
        )
        XCTAssertTrue(
            fastfile.contains(
                #"File.write(project_file_path, updated_contents)"#
            )
        )
        XCTAssertFalse(
            fastfile.contains("project.save"),
            "Build-number bumps must preserve the Xcode project file instead of reserializing unrelated objects."
        )
        XCTAssertFalse(
            fastfile.contains(
                #"configuration.build_settings.delete("CURRENT_PROJECT_VERSION")"#
            ),
            "Release automation must preserve build-number overrides created by Xcode."
        )
        XCTAssertEqual(
            fastfile.components(
                separatedBy: "set_shared_project_build_number!(next_build)"
            ).count - 1,
            2,
            "Every release build-number preparation path must synchronize the Xcode settings."
        )
    }

    func testFastlaneTreatsXcodeMarketingVersionAsReadOnlyAndAppliesItToEveryTarget() throws {
        let fastfile = try String(
            contentsOf: repositoryRoot.appendingPathComponent("fastlane/Fastfile"),
            encoding: .utf8
        )

        XCTAssertFalse(
            fastfile.contains("increment_version_number("),
            "Fastlane must never change the Xcode-owned x.y.z marketing version."
        )
        XCTAssertFalse(
            fastfile.contains("Auto-incrementing release version"),
            "Release automation must not invent a marketing version."
        )
        XCTAssertTrue(
            fastfile.contains("ensure_xcode_owned_marketing_version!(options)"),
            "Build-number preparation must reject Fastlane marketing-version overrides."
        )
        XCTAssertTrue(
            fastfile.contains("MARKETING_VERSION=#{Shellwords.escape(marketing_version)}"),
            "Archives must apply the app's Xcode marketing version to every shipped target."
        )

        let appStoreWorkflow = try String(
            contentsOf: repositoryRoot.appendingPathComponent(
                ".github/workflows/release-app-store.yml"
            ),
            encoding: .utf8
        )
        let selfReleaseWorkflow = try String(
            contentsOf: repositoryRoot.appendingPathComponent(
                ".github/workflows/release-self-release.yml"
            ),
            encoding: .utf8
        )

        for workflow in [appStoreWorkflow, selfReleaseWorkflow] {
            XCTAssertFalse(
                workflow.contains("inputs.version"),
                "Release workflows must use the marketing version checked into Xcode."
            )
        }
    }

    func testAppInfoPlistProhibitsMultipleInstances() throws {
        let appInfo = try String(
            contentsOf: repositoryRoot.appendingPathComponent("SnipSnipSnip-Info.plist"),
            encoding: .utf8
        )

        XCTAssertTrue(
            appInfo.contains("<key>LSMultipleInstancesProhibited</key>\n\t<true/>"),
            "Keep Launch Services configured to reject a second SnipSnipSnip process."
        )
    }

    func testBuiltAppProhibitsMultipleInstances() {
        XCTAssertEqual(
            Bundle.main.object(forInfoDictionaryKey: "LSMultipleInstancesProhibited") as? Bool,
            true,
            "The generated app bundle must prohibit multiple instances, not just its source plist."
        )
    }

    func testSingleInstanceEnforcementPrecedesAppModelCreation() throws {
        let appSource = try String(
            contentsOf: repositoryRoot.appendingPathComponent("SnipSnipSnip/SnipSnipSnipApp.swift"),
            encoding: .utf8
        )
        let enforcement = try XCTUnwrap(
            appSource.range(of: "SingleInstanceCoordinator.enforceAtLaunch()")
        )
        let modelCreation = try XCTUnwrap(
            appSource.range(of: "let model = AppModel()")
        )

        XCTAssertLessThan(
            enforcement.lowerBound,
            modelCreation.lowerBound,
            "Reject duplicate processes before constructing app services or shared-state stores."
        )
    }

    func testAppHostedUnitTestsDoNotConfigureLiveMenuBarCaptureServices() throws {
        let appSource = try String(
            contentsOf: repositoryRoot.appendingPathComponent("SnipSnipSnip/SnipSnipSnipApp.swift"),
            encoding: .utf8
        )
        let testGuard = try XCTUnwrap(
            appSource.range(of: "var shouldConfigureMenuBar = !AppModel.isRunningUnitTests")
        )
        let menuBarGuard = try XCTUnwrap(
            appSource.range(of: "if shouldConfigureMenuBar {")
        )
        let menuBarConfiguration = try XCTUnwrap(
            appSource.range(of: "MenuBarStatusController.shared.configure(")
        )

        XCTAssertLessThan(
            testGuard.lowerBound,
            menuBarGuard.lowerBound
        )
        XCTAssertLessThan(
            menuBarGuard.lowerBound,
            menuBarConfiguration.lowerBound,
            "The XCTest app host must not start the menu bar's live window-thumbnail refresh."
        )
    }

#if DEBUG
    @MainActor
    func testMenuBarUIFixtureRequiresBothExplicitLaunchArguments() {
        let composition = CompositionUITestLaunchSupport.launchArgument
        let menuBar = CompositionUITestLaunchSupport.menuBarLaunchArgument

        XCTAssertFalse(CompositionUITestLaunchSupport.includesMenuBar(in: []))
        XCTAssertFalse(CompositionUITestLaunchSupport.includesMenuBar(in: [composition]))
        XCTAssertFalse(CompositionUITestLaunchSupport.includesMenuBar(in: [menuBar]))
        XCTAssertTrue(CompositionUITestLaunchSupport.includesMenuBar(in: [composition, menuBar]))
        XCTAssertTrue(CompositionUITestLaunchSupport.includesMenuBar(in: [menuBar, composition]))
    }
#endif

    func testAppHostedUnitTestsUseIsolatedClipboardAndRecoveryStores() throws {
        let launchSupport = try String(
            contentsOf: repositoryRoot.appendingPathComponent(
                "SnipSnipSnip/Support/CompositionUITestLaunchSupport.swift"
            ),
            encoding: .utf8
        )

        XCTAssertTrue(launchSupport.contains("makeUnitTestHostAppModel()"))
        XCTAssertTrue(launchSupport.contains("SnipSnipSnip-UnitTestHost-"))
        XCTAssertTrue(launchSupport.contains("clipboardHistoryStore: ClipboardHistoryStore("))
        XCTAssertTrue(launchSupport.contains("loadStoredHistory: false"))
        XCTAssertTrue(launchSupport.contains("shouldStartArchiveMaintenance: false"))
    }

    func testWorkspaceInstructionsDocumentSingleInstanceDevelopmentRules() throws {
        let agents = try String(
            contentsOf: repositoryRoot.appendingPathComponent("AGENTS.md"),
            encoding: .utf8
        )
        let contributing = try String(
            contentsOf: repositoryRoot.appendingPathComponent("CONTRIBUTING.md"),
            encoding: .utf8
        )
        let sharedScheme = try String(
            contentsOf: repositoryRoot
                .appendingPathComponent("SnipSnipSnip.xcodeproj")
                .appendingPathComponent("xcshareddata/xcschemes/SnipSnipSnip.xcscheme"),
            encoding: .utf8
        )

        for requiredInstruction in [
            "## Single-Instance Development",
            "`LSMultipleInstancesProhibited`",
            "`SingleInstanceCoordinator`",
            "`xcodebuild build-for-testing`",
            "Run app-hosted XCTest suites in one host process",
            "Do not use `open -n`"
        ] {
            XCTAssertTrue(
                agents.contains(requiredInstruction),
                "AGENTS.md must retain the single-instance instruction: \(requiredInstruction)"
            )
        }

        XCTAssertTrue(contributing.contains("only one app process at a time"))
        XCTAssertTrue(contributing.contains("Quit any running copy"))
        XCTAssertTrue(contributing.contains("`xcodebuild build-for-testing`"))
        XCTAssertTrue(contributing.contains("Do not use `open -n`"))
        XCTAssertTrue(
            sharedScheme.contains(#"parallelizable = "NO""#),
            "The app-hosted test target must use one process because the app is single-instance."
        )
    }

    func testReleaseAutomationRunsTheCompleteSuiteAndRequiresHumanConfirmations() throws {
        let ciWorkflow = try String(
            contentsOf: repositoryRoot.appendingPathComponent(".github/workflows/ci-tests.yml"),
            encoding: .utf8
        )
        let releaseWorkflow = try String(
            contentsOf: repositoryRoot.appendingPathComponent(".github/workflows/release-app-store.yml"),
            encoding: .utf8
        )
        let selfReleaseWorkflow = try String(
            contentsOf: repositoryRoot.appendingPathComponent(".github/workflows/release-self-release.yml"),
            encoding: .utf8
        )
        let releaseTestGate = try String(
            contentsOf: repositoryRoot.appendingPathComponent("Tools/run-release-test-gate.sh"),
            encoding: .utf8
        )
        let sharedScheme = try String(
            contentsOf: repositoryRoot
                .appendingPathComponent("SnipSnipSnip.xcodeproj")
                .appendingPathComponent("xcshareddata/xcschemes/SnipSnipSnip.xcscheme"),
            encoding: .utf8
        )
        let fastfile = try String(
            contentsOf: repositoryRoot.appendingPathComponent("fastlane/Fastfile"),
            encoding: .utf8
        )

        XCTAssertFalse(ciWorkflow.contains("-only-testing"))
        XCTAssertFalse(releaseWorkflow.contains("-only-testing"))
        XCTAssertFalse(selfReleaseWorkflow.contains("-only-testing"))
        XCTAssertTrue(fastfile.contains("RELEASE_TEST_TARGETS_DEFAULT = [].freeze"))
        for workflow in [ciWorkflow, releaseWorkflow, selfReleaseWorkflow] {
            XCTAssertTrue(workflow.contains("Tools/run-release-test-gate.sh"))
            XCTAssertTrue(workflow.contains("SSS_RUN_EXTERNAL_HTML_BROWSER_TESTS"))
            XCTAssertTrue(workflow.contains("SSS_REQUIRE_EXTERNAL_HTML_BROWSERS"))
            XCTAssertFalse(workflow.contains("CODE_SIGNING_ALLOWED=NO"))
        }
        XCTAssertTrue(selfReleaseWorkflow.contains("needs: preflight"))
        XCTAssertTrue(releaseTestGate.contains("build-for-testing"))
        XCTAssertTrue(releaseTestGate.contains("test-without-building"))
        XCTAssertTrue(releaseTestGate.contains("codesign --force --sign -"))
        XCTAssertTrue(releaseTestGate.contains("-parallel-testing-enabled NO"))
        XCTAssertTrue(releaseTestGate.contains("runningApplicationsWithBundleIdentifier"))
        XCTAssertTrue(releaseTestGate.contains("com.oontz.SnipSnipSnip.Dev"))
        for browserEnvironmentName in [
            "SSS_RUN_EXTERNAL_HTML_BROWSER_TESTS",
            "SSS_REQUIRE_EXTERNAL_HTML_BROWSERS",
            "SSS_GOOGLE_CHROME_BINARY",
            "SSS_FIREFOX_BINARY",
        ] {
            XCTAssertTrue(releaseTestGate.contains(browserEnvironmentName))
            XCTAssertTrue(
                sharedScheme.contains(#"key = "\#(browserEnvironmentName)""#)
            )
            XCTAssertTrue(
                sharedScheme.contains(#"value = "$(\#(browserEnvironmentName))""#)
            )
        }
        let publicLanes = fastfile.components(separatedBy: "\n  lane :").dropFirst()
        for laneName in ["release", "self_release"] {
            let lane = try XCTUnwrap(
                publicLanes.first { $0.hasPrefix("\(laneName) ") },
                "The Fastfile must define the \(laneName) lane."
            )
            let runsReleaseTestGate = lane.split(separator: "\n").contains { line in
                line.trimmingCharacters(in: .whitespaces).hasPrefix("run_release_test_gate(")
            }
            XCTAssertTrue(
                runsReleaseTestGate,
                "The \(laneName) lane must run the complete release test gate."
            )
        }
        XCTAssertTrue(releaseWorkflow.contains("RELEASE_METADATA_READY: ${{ inputs.metadata_ready }}"))
        XCTAssertTrue(releaseWorkflow.contains("RELEASE_MANUAL_QA_CONFIRMED: ${{ inputs.manual_qa_confirmed }}"))
        XCTAssertFalse(releaseWorkflow.contains("RELEASE_METADATA_READY: true"))
        XCTAssertFalse(releaseWorkflow.contains("RELEASE_MANUAL_QA_CONFIRMED: true"))
    }

    private func buildSettingValues(named settingName: String, in project: String) -> [String] {
        let pattern = #"\#(settingName) = ([^;]+);"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return []
        }

        let range = NSRange(project.startIndex..<project.endIndex, in: project)
        return regex.matches(in: project, range: range).compactMap { match in
            guard let valueRange = Range(match.range(at: 1), in: project) else {
                return nil
            }

            return String(project[valueRange])
        }
    }

    private func targetBuildSettingValues(
        named settingName: String,
        targetName: String,
        in project: String
    ) -> [String] {
        let escapedTargetName = NSRegularExpression.escapedPattern(
            for: targetName
        )
        let configurationListPattern =
            #"([A-F0-9]+) /\* Build configuration list for PBXNativeTarget \""#
            + escapedTargetName
            + #"\" \*/ = \{.*?buildConfigurations = \((.*?)\);"#
        guard let listRegex = try? NSRegularExpression(
            pattern: configurationListPattern,
            options: [.dotMatchesLineSeparators]
        ) else {
            return []
        }

        let projectRange = NSRange(
            project.startIndex..<project.endIndex,
            in: project
        )
        guard let listMatch = listRegex.firstMatch(
            in: project,
            range: projectRange
        ),
        let entriesRange = Range(listMatch.range(at: 2), in: project) else {
            return []
        }

        let entries = String(project[entriesRange])
        let identifierPattern = #"([A-F0-9]+) /\* (?:Debug|Release) \*/"#
        guard let identifierRegex = try? NSRegularExpression(
            pattern: identifierPattern
        ) else {
            return []
        }
        let identifierRange = NSRange(
            entries.startIndex..<entries.endIndex,
            in: entries
        )
        let identifiers = identifierRegex.matches(
            in: entries,
            range: identifierRange
        ).compactMap { match -> String? in
            guard let range = Range(match.range(at: 1), in: entries) else {
                return nil
            }
            return String(entries[range])
        }

        return identifiers.flatMap { identifier -> [String] in
            let configurationPattern = NSRegularExpression.escapedPattern(
                for: identifier
            ) + #" /\* (?:Debug|Release) \*/ = \{.*?buildSettings = \{(.*?)\n\s*\};"#
            guard let configurationRegex = try? NSRegularExpression(
                pattern: configurationPattern,
                options: [.dotMatchesLineSeparators]
            ),
            let configurationMatch = configurationRegex.firstMatch(
                in: project,
                range: projectRange
            ),
            let settingsRange = Range(
                configurationMatch.range(at: 1),
                in: project
            ) else {
                return []
            }
            return buildSettingValues(
                named: settingName,
                in: String(project[settingsRange])
            )
        }
    }

}
