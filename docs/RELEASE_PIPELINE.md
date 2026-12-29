# Afterword Release & App Store Pipeline

This workflow lets daily personal development stay on CloudKit **Development** with zero disruption, while keeping the codebase and build pipeline clean to ship to **TestFlight / iOS App Store** and **notarized Mac direct distribution** whenever the product is ready.

---

## 1. Distribution Channels

Both channels share the same Private CloudKit container (`iCloud.com.kmedved.afterword`, Production):

| Platform / Targets | Channel | Signing & Runtime |
|---|---|---|
| `Afterword-iPhone` + embedded `Afterword-Watch`, `Afterword-Share`, `Afterword-Keyboard`, `Afterword-iPhoneWidgets` | **TestFlight & iOS App Store** | Automatic App Store Connect signing, `Distribution.xcconfig` (`Production`) |
| `Afterword-Mac` | **Direct Distribution (Developer ID + Notarized)** | Hardened Runtime (non-sandboxed, required for system-wide `CGEventTap` + Accessibility push-to-talk), `Distribution.xcconfig` (`Production`) |

> Why Mac distributes outside the Mac App Store: system-wide push-to-talk hotkey capture (`CGEventTap`) and cross-app text insertion (Accessibility / `⌘V`) are disallowed inside the Mac App Store App Sandbox. Direct Developer ID notarization is the standard path used by native Mac dictation tools while still sharing the same Production iCloud container with the iOS App Store app.

---

## 2. Daily Personal Builds vs. Distribution Builds

Entitlements are parameterized via `App/Config/Signing.xcconfig` (daily default) and `App/Config/Distribution.xcconfig` (opt-in archive override):

- **Daily personal installs (default — zero changes to existing workflow):**
  - `App/Config/Signing.xcconfig` sets `AFTERWORD_CLOUDKIT_ENVIRONMENT = Development` and `AFTERWORD_APS_ENVIRONMENT = development`.
  - Both `Debug` and `Release` builds installed directly to your Mac Studio, M5 Hub, iPhone Duo, iPhone 17 Pro Max, and Watch continue using your Development CloudKit data untouched.
- **Distribution archives (opt-in via `-xcconfig App/Config/Distribution.xcconfig`):**
  - `App/Config/Distribution.xcconfig` overrides `AFTERWORD_CLOUDKIT_ENVIRONMENT = Production` and `AFTERWORD_APS_ENVIRONMENT = production`.
  - Used exclusively by `scripts/release-archive.sh` (never affects local Xcode runs or daily installs).

### Building for your own devices

```bash
BUILD=$(git rev-list --count HEAD)   # so Settings, the logs and the keyboard's per-build guards can tell builds apart

xcodebuild -project Afterword.xcodeproj -scheme Afterword-Mac -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath <dir> -allowProvisioningUpdates \
  ARCHS=arm64 CURRENT_PROJECT_VERSION=$BUILD build
xcodebuild -project Afterword.xcodeproj -scheme Afterword-iPhone -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath <dir> -allowProvisioningUpdates \
  CURRENT_PROJECT_VERSION=$BUILD build
xcrun devicectl device install app --device <identifier> <dir>/Build/Products/Release-iphoneos/Afterword-iPhone.app
```

- `CURRENT_PROJECT_VERSION` on the command line reaches every target, so the Watch app and the extensions match the
  app. Counts can repeat across branches; the commit is what identifies a branch build.
- The Mac app is Apple silicon only. `ARCHS=arm64` keeps the packages it links from compiling for Intel too.
- iPhone, Watch and extension binaries are stripped; their symbols are in the `.dSYM` folders beside the app, which
  crash logs need. The Mac app keeps its symbols, so `sample` names functions on the hub.

### Installing on the iPhone over the air, from the hub (DEC-89 Option 1b)

When the phone is away from the hub's cable and `devicectl` can't reach it, the hub's own tailnet listener (`:10000`,
`training-pull.py serve-http` behind `tailscale serve`, never Funnel) serves one over-the-air install:

```bash
scripts/publish-ios-ota.sh --build                 # signed personal Release with xcodebuild (Xcode must be closed)
scripts/publish-ios-ota.sh --app <dir>/Build/Products/Release-iphoneos/Afterword-iPhone.app [--ttl-minutes 60]
```

It prints `https://<hub>:10000/ota/<token>/`; open it on the iPhone in Safari (on the tailnet) and tap Install. Install
over the app already there: deleting it first removes the keyboard's settings, its models and the Training Capture
clips still on the phone.

- **Capability URL, not a login.** iOS's installer (`appstored`) fetches the manifest and the `.ipa` out of process,
  without Safari's cookies or an `Authorization` header, so the page, `manifest.plist` and `Afterword-<sha>.ipa` live
  under an unguessable token (`secrets.token_urlsafe(32)`) that expires (60 minutes by default, at most a day). The
  hub keeps only the token's SHA-256 (`TrainingVault/ota/<sha256>/`, `0700`), matches it in constant time, and answers
  404 to anything else under `/ota` (other tokens, other file names, traversal). A new publish removes the old link;
  an expired one is deleted on its next request. Only `GET` and `HEAD` are served there; the bearer-token `/v1/*`
  routes are unchanged.
- **What it refuses:** an app that fails `codesign --verify --deep --strict`, one whose CloudKit environment isn't
  Development (a Production build would meet a different CloudKit environment on the phone), and one that isn't a
  personal build (no Training Capture in it).
- **What it checks:** the `.ipa` (`ditto`, then `unzip -t`), the manifest (`plutil -lint`), and then, over HTTPS, the
  page and the manifest (200) and `HEAD` on the `.ipa` (200 with its length), as Safari and the installer will ask.
  `--no-verify` skips the HTTPS check.
- The listener must run a `training-pull.py` with this change (`install-listener` restarts it from the vault's
  `bin/` copy).

---

## 3. Continuous Hygiene Checks (Run Anytime Today)

```bash
# 1. Full local verification gate (the preflight below, script and CLI checks, Core + KeyboardKit Simulator
#    tests, Mac + iOS/Watch/Share/Keyboard builds, and verification that unused
#    FluidAudio_LuxTtsG2pResources.bundle is stripped).
./scripts/verify-all.sh

# 2. Fast read-only App Store & Notarization preflight audit (flags any remaining pre-App-Store blockers).
./scripts/release-preflight.sh

# 3. Unsigned distribution archive dry-runs (proves Production entitlements + bundle hygiene with zero upload).
./scripts/release-archive.sh ios --dry-run
./scripts/release-archive.sh mac --dry-run
```

---

## 4. CloudKit Schema Pipeline (`App/Config/CloudKitSchema.ckdb`)

CloudKit Development creates fields lazily (JIT) only when a non-nil value is written, whereas **Production rejects any unknown record type or field**. To avoid missing nullable fields (`deletedAt`, `trashedAt`, `continuationOf`, `profileJSON`, `DictationProjectSymbols`, `DictationCloudSettings`), the full 14-record schema is version-controlled in `App/Config/CloudKitSchema.ckdb` and checked against Swift on every `./scripts/verify-all.sh` run.

When ready to promote the schema to Production (one-time before first TestFlight/Production build, and whenever a record type/field is added):

```bash
# 1. Save a CloudKit Management Token from CloudKit Console -> Settings -> Tokens (one-time).
xcrun cktool save-token --type management

# 2. Validate and import all 14 record types + nullable fields into Development.
./scripts/cloudkit-schema.sh import

# 3. Promote Development -> Production in CloudKit Console (Apple blocks CLI writes to Production):
#    https://icloud.developer.apple.com/dashboard/database/iCloud.com.kmedved.afterword/schema/deploy
#    Click "Deploy Schema Changes..."

# 4. Confirm Production matches the declarative schema.
./scripts/cloudkit-schema.sh export production
```

---

## 5. Checklist When Ready for TestFlight / App Store Primetime

1. **Resolve Watch background mode (`Guideline 2.5.4`):**
   - Complete the Watch wrist-down check on a physical Watch ([SPEC.md](../SPEC.md#hardware-checks)).
   - Remove `WKBackgroundModes = physical-therapy` from `App/Config/Watch-Info.plist` (leaving App-Store-safe `UIBackgroundModes = audio`) and remove/gate `WKExtendedRuntimeSession` in `App/Shared/AudioCaptureService.swift` if audio background mode covers target recording duration.
   - Confirm `./scripts/release-preflight.sh --strict` exits `0` with `pre-App-Store blockers=0`.
2. **Deploy CloudKit Production schema** (Section 4 above).
3. **Run full automated gates:** `./scripts/verify-all.sh` and `./scripts/release-preflight.sh --strict`.
4. **Archive & ship iOS + Watch + Share + Keyboard to TestFlight / App Store Connect:**
   ```bash
   ./scripts/release-archive.sh ios --version 1.0 --build 1 --export     # inspect .ipa locally
   ./scripts/release-archive.sh ios --version 1.0 --build 1 --upload     # upload to App Store Connect
   ```
5. **Archive, Developer ID sign, notarize, & staple Mac app:**
   ```bash
   # One-time notarytool keychain profile setup:
   xcrun notarytool store-credentials "afterword-notary" --apple-id "<APPLE_ID>" --team-id "<TEAM_ID>"

   ./scripts/release-archive.sh mac --version 1.0 --build 1 --notarize --notary-profile afterword-notary
   ```
6. **App Store Connect metadata (one-time):**
   - App Privacy nutrition label matching `App/Config/PrivacyInfo.xcprivacy` (zero tracking; Private iCloud data only; optional user-supplied BYOK Anthropic text cleanup disclosed as opt-in).
   - Keyboard Full Access rationale in Review Notes (microphone dictation, App Group model storage, and optional smart autocorrect model — all on-device, zero keystroke telemetry).
   - Privacy Policy & Support URLs.
