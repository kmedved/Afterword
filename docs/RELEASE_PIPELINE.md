# Afterword Release & App Store Pipeline

This workflow lets daily personal development stay on CloudKit **Development** with zero disruption, while keeping the codebase and build pipeline clean to ship to **TestFlight / iOS App Store** and **notarized Mac direct distribution** whenever the product is ready.

---

## 1. Distribution Channels

Both channels share the same Private CloudKit container (`iCloud.com.kmedved.afterword`, Production):

| Platform / Targets | Channel | Signing & Runtime |
|---|---|---|
| `Afterword-iPhone` + embedded `Afterword-Watch`, `Afterword-Share`, `Afterword-Keyboard` | **TestFlight & iOS App Store** | Automatic App Store Connect signing, `Distribution.xcconfig` (`Production`) |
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

---

## 3. Continuous Hygiene Checks (Run Anytime Today)

```bash
# 1. Full local verification gate (notices parity, PrivacyInfo.xcprivacy, CloudKitSchema.ckdb parity,
#    271 Core tests, 42+ KeyboardKit Simulator tests, Mac + iOS/Watch/Share/Keyboard + Bench builds,
#    and verification that unused FluidAudio_LuxTtsG2pResources.bundle is stripped).
./scripts/verify-all.sh

# 2. Fast read-only App Store & Notarization preflight audit (flags any remaining pre-App-Store blockers).
./scripts/release-preflight.sh

# 3. Unsigned distribution archive dry-runs (proves Production entitlements + bundle hygiene with zero upload).
./scripts/release-archive.sh ios --dry-run
./scripts/release-archive.sh mac --dry-run
```

---

## 4. CloudKit Schema Pipeline (`App/Config/CloudKitSchema.ckdb`)

CloudKit Development creates fields lazily (JIT) only when a non-nil value is written, whereas **Production rejects any unknown record type or field**. To avoid missing nullable fields (`deletedAt`, `trashedAt`, `continuationOf`, `profileJSON`, `DictationProjectSymbols`), the full 7-record schema is version-controlled in `App/Config/CloudKitSchema.ckdb` and checked against Swift on every `./scripts/verify-all.sh` run.

When ready to promote the schema to Production (one-time before first TestFlight/Production build, and whenever a record type/field is added):

```bash
# 1. Save a CloudKit Management Token from CloudKit Console -> Settings -> Tokens (one-time).
xcrun cktool save-token --type management

# 2. Validate and import all 7 record types + nullable fields into Development.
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
   - Complete physical Watch Ultra 3 wrist-down Spike 0 testing.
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
