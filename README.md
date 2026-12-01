# Afterword

Personal audio recorder and local transcript library for Apple Watch, iPhone, and Mac.

See [SPEC.md](SPEC.md) for the consensus architecture (crash-safe ADTS capture, WatchConnectivity receipts + permanent ingest ledger, two-zone private CloudKit via `CKSyncEngine`, unsandboxed Mac app running Apple Speech and MacWhisper's `mw` CLI) and the Hardware Spike 0 plan.

## Layout

- `SPEC.md` — Consensus product and technical specification
- `Packages/AfterwordCore` — Shared Swift 6 package (models, SHA-256 digests, local recording repository & tombstones, Watch outbox/inbox sync, persisted Mac transcription queue with crash-loop guard, Apple Speech engine, MacWhisper `mw` CLI engine & parsers)

## Running Core Tests

```bash
cd Packages/AfterwordCore
swift test
```

> While using Command Line Tools before full Xcode is installed, pass the TestingMacros plugin path:
>
> ```bash
> swift test -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
> ```
