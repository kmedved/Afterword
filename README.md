# Afterword

Personal audio recorder and local transcript library for Apple Watch, iPhone, and Mac.

## Documentation

- [AGENTS.md](AGENTS.md) — Quick-start handoff for fresh coding sessions (current status, Spike 0 entry point, non-negotiable invariants)
- [SPEC.md](SPEC.md) — Consensus product and technical specification (capture, WatchConnectivity, two-zone CloudKit, unsandboxed Mac app with Apple Speech + MacWhisper `mw`, Spike 0 & milestones)
- [docs/DECISIONS.md](docs/DECISIONS.md) — Architecture decision record, empirical crash-test evidence, rejected alternatives, and Spike 0 fallback gates

## Layout

- `Packages/AfterwordCore` — Shared Swift 6 package (models, SHA-256 digests, local recording repository & tombstones, Watch outbox/inbox/ledger sync, persisted Mac transcription queue with crash-loop guard, Apple Speech engine, MacWhisper `mw` CLI adapter & JSON/SRT/VTT parsers)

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
