#if os(macOS)
import Foundation

/// `afterword-import`: hub-side bulk import (plan → review → commit → approve upload). See docs/IMPORT.md.
///
/// Output is counts only. The private plan (with titles, for a future review UI) goes to
/// `<staging>/<batch>/plan.json` with owner-only permissions and never to stdout.
public enum AfterwordImportCLI {
    public struct Output: Sendable, Equatable {
        public var exitCode: Int32
        public var stdout: String
        public var stderr: String

        public init(exitCode: Int32 = 0, stdout: String = "", stderr: String = "") {
            self.exitCode = exitCode
            self.stdout = stdout
            self.stderr = stderr
        }
    }

    public static let usage = """
    afterword-import — bulk-import Just Press Record, MacWhisper, and Voice Memos into one Afterword library

    Usage:
      afterword-import plan   --library-root PATH [--jpr ZIP|DIR] [--macwhisper SNAPSHOT_DIR]
                              [--voice-memos default|DIR] [--staging DIR] [--batch ID] [--include-podcasts]
      afterword-import summary --plan PLAN.json [--json]
      afterword-import decide  --plan PLAN.json <review-id|all> merge|keep-both
      afterword-import commit  --plan PLAN.json --library-root PATH [--keep-pending-as-both] [--allow-live-library]
      afterword-import verify  --plan PLAN.json --library-root PATH [--skip-audio-hash]
      afterword-import approve-upload --library-root PATH <batch-id>
      afterword-import ledger  --library-root PATH

    Planning never writes to sources or the library. Commit writes only to --library-root and refuses the live
    Afterword library unless --allow-live-library is given. Nothing is uploaded until approve-upload.
    """

    public static func run(arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment) async -> Output {
        guard let command = arguments.first, !["-h", "--help", "help"].contains(command) else {
            return Output(stdout: usage + "\n")
        }
        do {
            var flags = try Flags.parse(Array(arguments.dropFirst()))
            switch command {
            case "plan": return try plan(&flags, environment: environment)
            case "summary": return try summary(flags)
            case "decide": return try decide(flags)
            case "commit": return try await commit(flags, environment: environment)
            case "verify": return try await verify(flags)
            case "approve-upload": return try approve(flags)
            case "ledger": return try ledgerReport(flags)
            default: return Output(exitCode: 2, stderr: "error: unknown command '\(command)'\n")
            }
        } catch {
            return Output(exitCode: 1, stderr: "error: \(error.localizedDescription)\n")
        }
    }

    struct CLIError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    struct Flags {
        var values: [String: String] = [:]
        var switches: Set<String> = []
        var positionals: [String] = []

        static let valued: Set<String> = ["--library-root", "--jpr", "--macwhisper", "--voice-memos", "--staging", "--batch", "--plan"]

        static func parse(_ args: [String]) throws -> Flags {
            var flags = Flags()
            var index = 0
            while index < args.count {
                let arg = args[index]
                if valued.contains(arg) {
                    guard index + 1 < args.count else { throw CLIError(message: "missing value for \(arg)") }
                    flags.values[arg] = args[index + 1]
                    index += 2
                } else if arg.hasPrefix("--") {
                    flags.switches.insert(arg)
                    index += 1
                } else {
                    flags.positionals.append(arg)
                    index += 1
                }
            }
            return flags
        }

        func url(_ key: String) -> URL? {
            values[key].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        }

        func require(_ key: String) throws -> URL {
            guard let url = url(key) else { throw CLIError(message: "\(key) is required") }
            return url
        }
    }

    static func liveLibraryRoot(environment: [String: String]) -> URL {
        AfterwordCLI.defaultRootURL(environment: environment)
    }

    static func defaultStaging(environment: [String: String]) -> URL {
        liveLibraryRoot(environment: environment).appendingPathComponent("ImportStaging", isDirectory: true)
    }

    static func privateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = url
        try? mutable.setResourceValues(values)
    }

    static func readers(from descriptors: [ImportSourceDescriptor], sourcesStaging: URL) -> [any ImportSourceReader] {
        descriptors.map { descriptor -> any ImportSourceReader in
            let url = URL(fileURLWithPath: descriptor.path)
            switch descriptor.kind {
            case .justPressRecord: return JustPressRecordSource(path: url, stagingDirectory: sourcesStaging)
            case .macWhisper: return MacWhisperSource(snapshotDirectory: url)
            case .voiceMemos: return VoiceMemosSource(path: url, stagingDirectory: sourcesStaging)
            case .afterwordLibrary: return AfterwordLibrarySource(libraryRoot: url)
            }
        }
    }

    static func plan(_ flags: inout Flags, environment: [String: String]) throws -> Output {
        let libraryRoot = try flags.require("--library-root")
        let staging = flags.url("--staging") ?? defaultStaging(environment: environment)
        let batch = flags.values["--batch"] ?? ImportIdentity.newBatchID()
        guard batch.range(of: #"^[A-Za-z0-9._-]{1,80}$"#, options: .regularExpression) != nil else {
            throw CLIError(message: "invalid --batch")
        }
        try privateDirectory(staging)
        let batchDir = staging.appendingPathComponent(batch, isDirectory: true)
        try privateDirectory(batchDir)
        let sourcesStaging = staging.appendingPathComponent("sources", isDirectory: true)
        try privateDirectory(sourcesStaging)

        var descriptors: [ImportSourceDescriptor] = [ImportSourceDescriptor(kind: .afterwordLibrary, path: libraryRoot.path)]
        if let jpr = flags.url("--jpr") {
            descriptors.append(ImportSourceDescriptor(kind: .justPressRecord, path: jpr.path))
        }
        if let snapshot = flags.url("--macwhisper") {
            descriptors.append(ImportSourceDescriptor(kind: .macWhisper, path: snapshot.path))
        }
        if let memos = flags.values["--voice-memos"] {
            let url = memos == "default" ? VoiceMemosSource.defaultLibraryURL : URL(fileURLWithPath: (memos as NSString).expandingTildeInPath)
            descriptors.append(ImportSourceDescriptor(kind: .voiceMemos, path: url.path))
        }

        let ledger = ImportLedger(url: ImportLedger.defaultURL(libraryRoot: libraryRoot))
        let index = ImportLedgerIndex(entries: try ledger.entries())
        let layout = RecordingStoreLayout(rootURL: libraryRoot)
        let progressLines = ProgressSink()
        var planner = ImportPlanner(
            batchID: batch,
            options: ImportPlanOptions(includePodcasts: flags.switches.contains("--include-podcasts")),
            readers: readers(from: descriptors, sourcesStaging: sourcesStaging),
            ledger: index,
            libraryState: { id in
                guard let data = try? Data(contentsOf: layout.manifestURL(for: id)) else { return nil }
                return try? AfterwordJSONCoding.makeDecoder().decode(RecordingManifest.self, from: data)
            },
            analysisCache: staging.appendingPathComponent("analysis-cache", isDirectory: true)
        )
        planner.progress = { line in progressLines.write(line) }
        let plan = planner.makePlan()
        try writePrivate(AfterwordJSONCoding.makeEncoder().encode(plan), to: batchDir.appendingPathComponent("plan.json"))
        let summary = ImportSummary.make(plan)
        try writePrivate(AfterwordJSONCoding.makeEncoder().encode(summary), to: batchDir.appendingPathComponent("summary.json"))
        let text = summary.renderText()
        try writePrivate(Data(text.utf8), to: batchDir.appendingPathComponent("summary.txt"))
        return Output(stdout: text + "Plan: \(batchDir.lastPathComponent)/plan.json (private)\n", stderr: progressLines.text)
    }

    final class ProgressSink: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func write(_ line: String) {
            lock.lock(); lines.append(line); lock.unlock()
            FileHandle.standardError.write(Data((line + "\n").utf8))
        }
        var text: String { "" }
    }

    static func writePrivate(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func loadPlan(_ flags: Flags) throws -> (ImportPlan, URL) {
        let url = try flags.require("--plan")
        let plan = try AfterwordJSONCoding.makeDecoder().decode(ImportPlan.self, from: Data(contentsOf: url))
        return (plan, url)
    }

    static func summary(_ flags: Flags) throws -> Output {
        let (plan, _) = try loadPlan(flags)
        let summary = ImportSummary.make(plan)
        if flags.switches.contains("--json") {
            return Output(stdout: String(decoding: try AfterwordJSONCoding.makeEncoder().encode(summary), as: UTF8.self) + "\n")
        }
        return Output(stdout: summary.renderText())
    }

    static func decide(_ flags: Flags) throws -> Output {
        var (plan, url) = try loadPlan(flags)
        guard flags.positionals.count == 2 else { throw CLIError(message: "decide needs <review-id|all> merge|keep-both") }
        let decision: ImportReview.Decision
        switch flags.positionals[1] {
        case "merge": decision = .merge
        case "keep-both", "keepBoth": decision = .keepBoth
        default: throw CLIError(message: "decision must be merge or keep-both")
        }
        var changed = 0
        for index in plan.reviews.indices where flags.positionals[0] == "all" || plan.reviews[index].id == flags.positionals[0] {
            plan.reviews[index].decision = decision
            changed += 1
        }
        guard changed > 0 else { throw CLIError(message: "no such review") }
        try writePrivate(AfterwordJSONCoding.makeEncoder().encode(plan), to: url)
        return Output(stdout: "Updated \(changed) review(s).\n")
    }

    static func commit(_ flags: Flags, environment: [String: String]) async throws -> Output {
        let (plan, planURL) = try loadPlan(flags)
        let libraryRoot = try flags.require("--library-root")
        let live = liveLibraryRoot(environment: environment).standardizedFileURL.resolvingSymlinksInPath()
        if libraryRoot.standardizedFileURL.resolvingSymlinksInPath().path == live.path && !flags.switches.contains("--allow-live-library") {
            throw CLIError(message: "refusing to commit into the live Afterword library without --allow-live-library")
        }
        let staging = planURL.deletingLastPathComponent()
        var committer = ImportCommitter(
            plan: plan,
            repository: FileRecordingRepository(rootURL: libraryRoot),
            ledger: ImportLedger(url: ImportLedger.defaultURL(libraryRoot: libraryRoot)),
            readers: readers(from: plan.sources, sourcesStaging: staging.deletingLastPathComponent().appendingPathComponent("sources", isDirectory: true)),
            stagingDirectory: staging
        )
        committer.pendingReviews = flags.switches.contains("--keep-pending-as-both") ? .keepBoth : .refuse
        let report: ImportCommitReport
        do {
            report = try await committer.commit()
        } catch {
            // Even a refused or interrupted commit may have finished some items: let a running app pick them up.
            _ = try? ImportLibraryChangeSignal.post(libraryRoot: libraryRoot, reason: "commit")
            throw error
        }
        _ = try? ImportLibraryChangeSignal.post(libraryRoot: libraryRoot, reason: "commit")
        let json = String(decoding: try AfterwordJSONCoding.makeEncoder().encode(report), as: UTF8.self)
        return Output(
            exitCode: report.succeeded ? 0 : 1,
            stdout: json + "\n",
            stderr: report.succeeded ? "" : report.renderText()
        )
    }

    /// The post-import checklist's mechanical part: every source item ↔ one recording or an explained skip, audio
    /// hashes, durations, dates, and transcripts. Exit code 1 when anything fails.
    static func verify(_ flags: Flags) async throws -> Output {
        let (plan, _) = try loadPlan(flags)
        let libraryRoot = try flags.require("--library-root")
        var verifier = ImportVerifier(
            plan: plan,
            repository: FileRecordingRepository(rootURL: libraryRoot),
            ledger: ImportLedger(url: ImportLedger.defaultURL(libraryRoot: libraryRoot))
        )
        verifier.hashAudio = !flags.switches.contains("--skip-audio-hash")
        let report = try await verifier.verify()
        return Output(exitCode: report.passed ? 0 : 1, stdout: report.renderText())
    }

    static func approve(_ flags: Flags) throws -> Output {
        let libraryRoot = try flags.require("--library-root")
        guard let batch = flags.positionals.first else { throw CLIError(message: "approve-upload needs <batch-id>") }
        var approvals = ImportUploadApprovals.load(libraryRoot: libraryRoot)
        approvals.approvedBatches[batch] = Date()
        try approvals.save(libraryRoot: libraryRoot)
        // A running app reconciles and starts the (paced) upload without a relaunch.
        try ImportLibraryChangeSignal.post(libraryRoot: libraryRoot, reason: "approve-upload")
        return Output(stdout: "Approved iCloud upload for \(batch) (paced).\n")
    }

    static func ledgerReport(_ flags: Flags) throws -> Output {
        let libraryRoot = try flags.require("--library-root")
        let entries = try ImportLedger(url: ImportLedger.defaultURL(libraryRoot: libraryRoot)).entries()
        var counts: [String: Int] = [:]
        for entry in entries { counts[entry.event.rawValue, default: 0] += 1 }
        let lines = counts.keys.sorted().map { "\($0): \(counts[$0]!)" }
        return Output(stdout: (["Ledger entries: \(entries.count)"] + lines).joined(separator: "\n") + "\n")
    }
}
#endif
