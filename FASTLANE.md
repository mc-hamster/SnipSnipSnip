# Fastlane Deployment Guide

This repository now has a project-local Fastlane setup for the `SnipSnipSnip` macOS app.

This guide assumes Fastlane is already installed locally, `fastlane/.env` is already configured, the App Store Connect API key file is in place, and Xcode signing already works for the `Release` configuration.

## Build Tooling License Note

SnipSnipSnip does not currently bundle third-party app libraries. The shipped app targets use Apple frameworks from the macOS SDK.

The repository does use Fastlane and its Ruby gem dependencies as build and release tooling, pinned by [Gemfile](Gemfile) and [Gemfile.lock](Gemfile.lock). Those tools are not copied into the app bundle. If this repository ever vendors those gems, distributes a prebuilt build environment, or adds runtime app dependencies, include the relevant third-party license notices with that distribution.

It is designed for:

- building the `SnipSnipSnip` release archive and exporting a Mac App Store package
- building a website-distribution archive with `SNIP_BUILD_TARGET=Self Release`
- publishing website-distribution builds to GitHub Releases
- uploading a build to TestFlight for internal testers
- uploading a build to TestFlight for external testers
- uploading and submitting a build to the App Store for release
- submitting an already-uploaded build to App Review later without rebuilding

## Lanes

### Validate local setup

```bash
./bin/fastlane mac doctor
```

This checks:

- the configured Xcode project exists
- the App Store Connect API key env vars are present
- the `.p8` key file is present
- the current app version and build number can be read

## Easy commands by target

### Internal testing

Use this to build a new archive, upload it, and make it available to internal TestFlight testers:

```bash
./bin/fastlane mac internal_testing
```

Common variations:

```bash
./bin/fastlane mac internal_testing changelog:"Bug fixes and editor polish"
./bin/fastlane mac internal_testing skip_waiting:false wait_timeout:5400
```

What to expect:

1. Fastlane uses the marketing version set on the app target in Xcode.
2. Fastlane bumps the build number automatically.
3. Fastlane builds the Release archive with `SNIP_BUILD_TARGET=Internal` and uploads it to TestFlight.
4. Fastlane returns after App Store Connect acknowledges the upload instead of blocking on Apple's processing queue.
5. Apple continues processing the build asynchronously without submitting it for external beta review.

To deliberately wait for full processing during an internal upload, pass `skip_waiting:false`. You can bound that wait with `wait_timeout:5400` (seconds).

### Upload for internal testing

```bash
./bin/fastlane mac internal_testing changelog:"Phase 3 polish and bug fixes"
```

If you omit `changelog`, Fastlane generates one from git commits since the last successful Fastlane upload for that lane and stores the upload state in `~/Library/Caches/SnipSnipSnip/fastlane/upload_state.json` by default.

Fastlane build products default to `~/Library/Caches/SnipSnipSnip/fastlane` and `~/Library/Developer/Xcode/DerivedData/SnipSnipSnip-fastlane` so archive/signing does not inherit file-provider metadata from a synced Documents folder.

What it does:

1. reads `MARKETING_VERSION` from the app target in Xcode
2. increments the build number above the current local and TestFlight build numbers
3. builds the `Release` archive with `SNIP_BUILD_TARGET=Internal`
4. exports a Mac App Store package
5. uploads it to TestFlight and returns after App Store Connect acknowledges the build

### Upload for external testing

Use this to build a new archive and submit it to the `External Testers` TestFlight group:

```bash
./bin/fastlane mac external_testing
```

This repo already defaults `TESTFLIGHT_GROUPS` to `External Testers` in `fastlane/.env`, so the plain command is usually enough. Fastlane builds this archive with `SNIP_BUILD_TARGET=External`, which disables internal/dev-only feature flags.

To distribute to external testers:

```bash
TESTFLIGHT_GROUPS="External Testers" \
TESTFLIGHT_NOTIFY_EXTERNAL_TESTERS=true \
./bin/fastlane mac external_testing changelog:"Release candidate 1"
```

`TESTFLIGHT_GROUPS` is required for external distribution.

External distribution waits for Apple to finish processing because Fastlane cannot assign an unprocessed build to testers. The wait is capped at 5,400 seconds by default. Override it with `wait_timeout:<seconds>` or `TESTFLIGHT_WAIT_PROCESSING_TIMEOUT_DURATION`.

If the build was already uploaded earlier and you only want to distribute that processed build to external testers, reuse it instead of uploading a new binary:

```bash
./bin/fastlane mac external_testing distribute_only:true version:1.0.13 build_number:18
```

If App Store Connect says another build is already in beta review for the same version, clear the older blocking build and retry:

```bash
./bin/fastlane mac clear_external_review version:1.0.13
./bin/fastlane mac external_testing distribute_only:true version:1.0.13 build_number:18
```

What `clear_external_review` actually does:

- It finds builds for that version that are stuck in external beta review.
- It expires the older blocking build so a newer build can be submitted.
- It does not rebuild anything.

### Build, upload, and submit to App Review

Use this to create a production upload and submit it for App Review:

```bash
./bin/fastlane mac release
```

Set the intended `x.y.z` marketing version on the app target in Xcode before running this lane. Fastlane treats that value as read-only and bumps only the build number.

Fastlane builds App Store archives with `SNIP_BUILD_TARGET=Release` and adds the Swift compilation condition `APP_STORE_BUILD`. That condition is authoritative: it disables Guide capture, UI Map, Auto Scroll, and all Accessibility-assisted workflows even if a runtime target is misconfigured, and compiles their live Accessibility/event-tap backends out of the App Store binary. Manual Scroll remains available through the shared Screen Recording-only backend.

Release safety checks are now enabled by default for `release` and `submit_review`. Before either lane can continue, set these environment variables to `true`:

- `RELEASE_METADATA_READY`
- `RELEASE_TESTS_CONFIRMED`
- `RELEASE_MANUAL_QA_CONFIRMED`

You can disable the gate only for emergencies with:

```bash
RELEASE_SAFETY_CHECKS=false
```

The `release` lane runs the complete `SnipSnipSnipTests` suite by default.
`RELEASE_TEST_ONLY` remains available for local diagnosis, but must not be used
for a production release. Skip the duplicate lane test only when CI already ran
the complete suite for the exact commit:

```bash
RELEASE_SKIP_TESTS=true
```

`RELEASE_MANUAL_QA_CONFIRMED=true` means the following checks passed on the
exact signed App Store/TestFlight candidate, not on an Xcode Debug build:

1. With Accessibility access removed, ordinary Region, Window, Fullscreen,
   recording, editor, archive, Clipboard History, automation, and on-screen
   window picking work without an Accessibility prompt. Screen capture still
   requests Screen Recording normally.
2. Guide creation is absent from the App Store main header, Capture menu, menu
   bar, Settings, onboarding, shortcut catalog, global hotkeys, and advertised
   App Shortcuts. Dedicated Guide and explicit UI Map automation return
   `proFeatureRequired` before permission work.
3. Representative `.sssguide` documents and recovery checkpoints open, edit,
   save, and export in the App Store edition. The native Pro notice appears
   only after the first successful Guide open, once per installation, and its
   Learn More action opens the product page without closing the document.
4. Representative `.sss` documents containing UI Map metadata round-trip in
   the App Store edition without metadata loss and retain pinned-overlay
   rendering.
5. App Store unattended automation saves inside Downloads and rejects an
   outside path clearly; an interactive save can use a user-selected location.
6. Screenshot capture, recording, Clipboard History opt-in, Share extension
   import, document reopen, copy, export, and launch-at-login smoke tests pass.
7. A Self Release candidate from the same commit passes Guide capture,
   pause/resume, recovery, automation, all exports, scrolling capture, and UI
   Map tests. UI Map excludes secure-field values and descendants.

### Build for website distribution

Use this to build a release archive with website-only feature flags enabled:

```bash
./bin/fastlane mac self_release
```

This lane builds the `Release` configuration with `SNIP_BUILD_TARGET=Self Release` using a Developer ID export profile for website distribution. It does not upload to App Store Connect, it explicitly clears `APP_STORE_BUILD`, and it stamps the app display name as `SnipSnipSnip Pro` for the website-distribution binary.

The Pro archive audit rejects StoreKit review request imports and the App Store write-review link. The public Mac App Store Release build owns the automatic rating request and the manual App Store review action.

By default, `self_release` also notarizes and staples the generated `.pkg` so downloaded installs should open without requiring users to manually clear quarantine attributes.

Self Release signing prerequisites on the build Mac:

- `Developer ID Application` certificate for team `8RN882MNR5`
- `Developer ID Installer` certificate for team `8RN882MNR5`

If either certificate is missing, Fastlane now stops before building with a clear error instead of failing later during notarization.

If you need to skip notarization temporarily (for example while debugging local signing), use:

```bash
SELF_RELEASE_NOTARIZE=false \
./bin/fastlane mac self_release
```

To build and publish the package to https://github.com/mc-hamster/SnipSnipSnip/releases:

```bash
GITHUB_TOKEN=ghp_xxx \
./bin/fastlane mac self_release_publish
```

To publish a beta that is clearly labeled and never selected as GitHub's latest stable release:

```bash
GITHUB_TOKEN=ghp_xxx \
./bin/fastlane mac self_release_beta
```

The beta lane always creates a fresh GitHub pre-release and explicitly sets `latest=false`. Its default tag is `vVERSION-beta.BUILD`, and its default title ends in `Self Release Beta`. The prerelease setting cannot be disabled through lane arguments, although `tag:...` and `release_name:...` can still customize the labels.

Common variations:

```bash
GITHUB_TOKEN=ghp_xxx \
./bin/fastlane mac self_release_publish changelog:"Website release with scrolling capture fixes"

GITHUB_TOKEN=ghp_xxx \
./bin/fastlane mac self_release_publish draft:true

GITHUB_TOKEN=ghp_xxx \
./bin/fastlane mac self_release_publish prerelease:false
```

You can also publish through `self_release` directly:

```bash
GITHUB_TOKEN=ghp_xxx \
./bin/fastlane mac self_release publish:true
```

Publishing details:

1. Commit source changes before publishing. Fastlane requires a clean checkout before its build-number bump. Publishing tests and archives a temporary detached source snapshot of that commit, so editor saves in the normal checkout cannot enter the package. The snapshot is removed when the run finishes or fails. It also verifies tracked source against the recorded commit after testing, after preparing the build number, after archiving, and immediately before reserving the publication tag. Only the exact build-number edit allocated by this run is allowed; other project edits, source edits, deletions, untracked files, or a changed commit stop publication.
2. For publishing, Fastlane reads all remote Git tags and chooses a build above both the local build and every recognized `vVERSION-self.BUILD` or `vVERSION-beta.BUILD` tag, including tags reserved by an interrupted run. Authentication or lookup errors stop the build. Build-only runs increment the local build without requiring GitHub access.
3. Fastlane builds with `SNIP_BUILD_TARGET=Self Release` and notarizes and staples the generated package by default.
4. Fastlane atomically reserves a fresh tag at the exact source commit being built. An existing tag is an error; no published asset is overwritten, even with `draft:true`. Concurrent publishers may cause one run to fail safely; rerun to allocate a new build.
5. Fastlane creates a new GitHub release (default repo `mc-hamster/SnipSnipSnip`) using that verified tag and uploads exactly this run's `SnipSnipSnip.pkg`. Arbitrary `asset_path` overrides are rejected. Release notes are passed through a temporary text file, preserving quotes and newlines.

If publication is interrupted after tag reservation, rerun the lane for a fresh build/tag. Inspect or remove abandoned drafts/tags manually; the lane never replaces them. `draft:true` always creates a new unpublished release.

Self Release GitHub releases default to pre-release and explicitly avoid being marked as Latest. Promote known-good builds to a stable release and Latest manually from GitHub. The in-app checker uses GitHub’s latest stable endpoint, so it never offers a prerelease. It compares marketing version first and build number second, including updates between builds of the same version. Alternatively, publish a reviewed stable candidate with `prerelease:false`.

Optional publish parameters:

- `repository:owner/name` to override the destination repo (default `mc-hamster/SnipSnipSnip`)
- `tag:vVERSION-self.BUILD` (or `vVERSION-beta.BUILD`) to select a channel label; VERSION and BUILD must match the allocated build, so normally omit this option
- `release_name:"SnipSnipSnip Pro 1.0.18 Website"` to override the release title
- `draft:true` for draft release state
- `prerelease:false` only if you intentionally want to publish a Self Release as a normal release

### Build target feature flags

The app reads `SnipBuildTarget` from its bundle Info.plist. Local Xcode `Debug` builds default to `Dev`, local Xcode `Release` builds default to `Release`, and Fastlane can stamp shipped builds as `Internal`, `External`, `Release`, or `Self Release`.

Current gated features:

- Presentation export styling is currently enabled for `Dev` and disabled for `Internal`, `External`, `Release`, and `Self Release`.
- Guide capture, Scrolling Capture, connected-device capture, and UI Map are enabled for `Dev` and `Self Release`.
- Accessibility automation and Pro update checks are enabled only for `Self Release`.
- `Internal`, `External`, and `Release` expose none of those gated capabilities.
- Local Xcode `Debug` / `Dev` builds and Fastlane `Self Release` builds run without App Sandbox so Accessibility-backed Guide, Auto Scroll, UI Map, and Pro automation can operate after user consent.
- Fastlane `Internal`, `External`, and App Store `Release` builds all keep App Sandbox and `APP_STORE_BUILD`. Live Accessibility, UI Map capture, Guide event monitoring/caption capture, and Guide capture coordinators are replaced by unavailable implementations that make no cross-app calls.
- After every archive, Fastlane inspects every Mach-O executable. All editions reject the private `_AXUIElementGetWindow` import. App Store archives additionally fail before packaging/upload when any executable lacks App Sandbox or imports AX client calls or `CGEventTapCreate`.
- Sandboxed builds carry a Downloads read/write entitlement for unattended
  automation output. The automation layer rejects other unattended destinations
  before writing; interactive save panels still grant user-selected access.

Before relying on `release`, verify all of the following manually in App Store Connect and Xcode:

1. The app record is fully configured for App Store release, not just TestFlight.
2. The app already has required App Store metadata, pricing, categories, and screenshots in App Store Connect.
3. The Release build signs correctly for App Store distribution on this Mac.
4. The export compliance answer is correct in `fastlane/.env` via `USES_NON_EXEMPT_ENCRYPTION=false` for this app.
5. A valid editable App Store version exists in App Store Connect or can be created by the upload.
6. The privacy policy and App Store metadata explicitly say that the App Store
   edition does not request Accessibility, that Guide creation is Pro-only, and
   that existing `.sssguide` documents can still be edited and exported.
7. The product website feature comparison lists Guide creation under Pro and
   documents App Store `.sssguide` editing/export compatibility.

Important limitation: the `release` and `submit_review` lanes intentionally use `skip_metadata: true` and `skip_screenshots: true`, so they do not upload store listing content. That content must already be complete in App Store Connect.

By default this lane:

- increments the build number
- builds and uploads a new package
- submits the uploaded build for review
- does not automatically release after approval
- skips metadata and screenshots uploads

To enable automatic release after approval:

```bash
APP_STORE_AUTOMATIC_RELEASE=true \
./bin/fastlane mac release
```

Recommended first production test:

```bash
./bin/fastlane mac doctor
RELEASE_METADATA_READY=true \
RELEASE_TESTS_CONFIRMED=true \
RELEASE_MANUAL_QA_CONFIRMED=true \
./bin/fastlane mac release
```

Then confirm in App Store Connect that the build attached to the intended App Store version and that submission succeeded before treating this lane as production-ready.

### Submit an already-uploaded build later

If you already uploaded a build earlier and just want to submit it for review:

```bash
./bin/fastlane mac submit_review build_number:42
```

If you omit `build_number`, Fastlane will try to submit the latest processed build for the current editable version.

## Common release flow

### TestFlight first, then App Store

Use this when you want to test a build before production:

```bash
./bin/fastlane mac internal_testing changelog:"Release candidate"
```

Wait for the build to finish processing in App Store Connect, then either:

```bash
./bin/fastlane mac submit_review
```

or:

```bash
./bin/fastlane mac submit_review build_number:42
```

`submit_review` has the same prerequisites and safety confirmations as `release`: App Store metadata/screenshots must already be complete in App Store Connect, and release confirmations must be set.

### Direct App Store submission

Use this when you want Fastlane to build, upload, and submit immediately:

```bash
RELEASE_METADATA_READY=true \
RELEASE_TESTS_CONFIRMED=true \
RELEASE_MANUAL_QA_CONFIRMED=true \
./bin/fastlane mac release
```

## CI automation

Three GitHub Actions workflows are included:

- `.github/workflows/ci-tests.yml`: runs `xcodebuild test` on pull requests and pushes to `main`.
- `.github/workflows/release-app-store.yml`: manual (`workflow_dispatch`) App Store release workflow with:
	- preflight test gate
	- environment approval gate (`app-store-production`)
	- Fastlane doctor + release execution
	- App Store Connect API key loaded from GitHub Secrets
- `.github/workflows/release-self-release.yml`: manual (`workflow_dispatch`) website release workflow that builds with `SNIP_BUILD_TARGET=Self Release` and publishes the package to GitHub Releases.

Required repository secrets for the release workflow:

- `APP_STORE_CONNECT_API_KEY_KEY_ID`
- `APP_STORE_CONNECT_API_KEY_ISSUER_ID`
- `APP_STORE_CONNECT_API_KEY_P8_BASE64`

The website release workflow uses the built-in `GITHUB_TOKEN` with `contents: write` permissions. Configure these repository secrets before running it:

- `SELF_RELEASE_CERTIFICATES_P12_BASE64`: base64 of a password-protected PKCS#12 export containing both **Developer ID Application** and **Developer ID Installer** identities, including their private keys, for team `8RN882MNR5`.
- `SELF_RELEASE_CERTIFICATES_PASSWORD`: the password for that PKCS#12 export.
- `APP_STORE_CONNECT_API_KEY_KEY_ID`, `APP_STORE_CONNECT_API_KEY_ISSUER_ID`, and `APP_STORE_CONNECT_API_KEY_P8_BASE64`: the notarization API key identifiers and base64-encoded `.p8` file.

The workflow fails early for missing secrets, imports signing identities into a temporary keychain, supplies the notarization key, and removes the temporary keychain and credential files in an always-run cleanup step. Changelog input is passed as one literal argument through an environment variable and Bash array.

Offline Pro publishing regression checks run in CI and can be run locally with `ruby Tools/tests/test_self_release.rb`. They do not sign, notarize, upload, or modify GitHub.

## Encryption flag

The app now declares export compliance directly in [SnipSnipSnip-Info.plist](SnipSnipSnip-Info.plist) with `ITSAppUsesNonExemptEncryption=false`, so TestFlight and App Store uploads include the answer from the app bundle metadata.

If the app ever starts using non-exempt encryption, change that plist value to `true` and keep the Fastlane environment flag aligned:

```bash
USES_NON_EXEMPT_ENCRYPTION=false
```

Set it to `true` if the app really does use non-exempt encryption.

## Notes about versioning

- `MARKETING_VERSION` is the user-facing version, for example `1.0.1`.
- `CURRENT_PROJECT_VERSION` is the build number.
- The Fastlane lanes auto-increment the build number before each upload.
- Fastlane updates `CURRENT_PROJECT_VERSION` without replacing the shipped
  Info.plists' `$(CURRENT_PROJECT_VERSION)` references.
- Set `MARKETING_VERSION` in Xcode before starting a build lane. Passing
  `version:...` to a build lane is rejected so a release cannot silently differ
  from the version checked into the project.
- `version:...` remains available only for lanes that locate an existing remote
  build, such as `external_testing distribute_only:true`,
  `clear_external_review`, and `submit_review`.

## Troubleshooting

### `fastlane` command not found

Use Bundler:

```bash
gem install bundler
bundle install
./bin/fastlane mac doctor
```

Or install the Homebrew formula:

```bash
brew install fastlane
fastlane mac doctor
```

### Signing or provisioning errors

This setup relies on Xcode-managed signing. Open Xcode, fix signing for the `Release` configuration, then rerun the lane.

### Build uploads but cannot update tester distribution info

The App Store Connect account or API key role is too limited. Use an account with `App Manager` or `Admin` permissions.

### App Store submission needs metadata

The current lanes intentionally skip metadata and screenshots uploads. Manage those in App Store Connect for now, or extend Fastlane later with `fastlane/metadata`.

## Development and shipping namespaces

Xcode Debug builds use `com.oontz.SnipSnipSnip.Dev` (**SnipSnipSnip Dev**), while TestFlight, App Store, and GitHub builds retain `com.oontz.SnipSnipSnip`. Each permits one process, and Dev can run alongside a distributed copy. Dev has independent permissions, preferences, keychain encryption keys, and default app-owned storage (`~/Library/Application Support/SnipSnipSnip Dev`). Shipping paths and existing data stay unchanged. Do not select the same custom history folder in both apps.

The Debug bundle's CLI targets Dev; the shipping CLI targets the shipping app. Set `SSSCTL` to the Debug bundle's `Contents/Library/Helpers/snipsnipsnipctl` when running CLI samples against Dev. AppleScript addresses Dev with `tell application id "com.oontz.SnipSnipSnip.Dev"`. Dev registers `snipsnipsnip-dev://`; shipping retains `snipsnipsnip://`. URL samples accept `SSS_URL_SCHEME=snipsnipsnip-dev` with unchanged procedure basenames and parameters. The Share extension follows its containing app's namespace. Document formats remain compatible across builds.

The disposable automation sample validator targets Dev and substitutes that identity into AppleScript fixtures. The serial XCTest gate checks the selected configuration's namespace, so a shipping copy may remain open during Debug tests. Grant Dev access once and keep Apple Development signing and team stable for subsequent rebuilds; macOS may ask again if the code-signing identity changes. No permission resets or shipping-data migration occur. The system clipboard and global shortcut registrations remain shared macOS resources; assign different shortcuts if both copies are active.

The Debug product is **SnipSnipSnip Dev.app**, with executable **SnipSnipSnip Dev**, so Finder and macOS permission setup can distinguish it from the shipping **SnipSnipSnip.app**. The Swift module remains `SnipSnipSnip`. When adding Dev manually to a permission list, select the Dev product in Xcode’s DerivedData.
