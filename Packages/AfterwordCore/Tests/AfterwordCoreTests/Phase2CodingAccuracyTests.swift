import Foundation
import Testing
@testable import AfterwordCore

@Suite("Phase 2 Spoken Code Symbols, Lowercase Terms, and Insertion Protection")
struct Phase2CodeFormattingTests {
    private let codeOptions = DictationFormatter.Options(
        endsWithPeriod: false,
        codeSymbols: true,
        preserveLowercaseTerms: true
    )

    @Test("CLI flags: long flags, hyphenated flags, and CLI-contextual short flags")
    func cliFlags() {
        #expect(
            DictationFormatter.format("run swift test dash dash verbose", style: .clean, options: codeOptions)
                == "Run swift test --verbose"
        )
        #expect(
            DictationFormatter.format("git push double dash dry dash run", style: .clean, options: codeOptions)
                == "Git push --dry-run"
        )
        #expect(
            DictationFormatter.format("git commit dash m fix bug", style: .clean, options: codeOptions)
                == "Git commit -m fix bug"
        )
        #expect(
            DictationFormatter.format("run tests, dash-dash json", style: .clean, options: codeOptions)
                == "Run tests --json"
        )
    }

    @Test("Files, paths, dotfiles, and extensions")
    func filesAndPaths() {
        #expect(
            DictationFormatter.format("open main dot swift", style: .clean, options: codeOptions)
                == "Open main.swift"
        )
        #expect(
            DictationFormatter.format("check docs slash decisions dot md", style: .clean, options: codeOptions)
                == "Check docs/decisions.md"
        )
        #expect(
            DictationFormatter.format("edit dot gitignore and dot env", style: .clean, options: codeOptions)
                == "Edit .gitignore and .env"
        )
        #expect(
            DictationFormatter.format("main dot swift has a warning", style: .clean, options: codeOptions)
                == "main.swift has a warning"
        )
        #expect(
            DictationFormatter.format("open app slash mac slash dictation", style: .clean, options: codeOptions)
                == "Open app/mac/dictation"
        )
    }

    @Test("Casing commands and underscores")
    func casingAndUnderscores() {
        #expect(
            DictationFormatter.format("rename it to camel case foo bar baz", style: .clean, options: codeOptions)
                == "Rename it to fooBarBaz"
        )
        #expect(
            DictationFormatter.format("create pascal case dictation pipeline in swift", style: .clean, options: codeOptions)
                == "Create DictationPipeline in swift"
        )
        #expect(
            DictationFormatter.format("set snake case max retry count to 3", style: .clean, options: codeOptions)
                == "Set max_retry_count to 3"
        )
        #expect(
            DictationFormatter.format("add screaming snake case max retries", style: .clean, options: codeOptions)
                == "Add MAX_RETRIES"
        )
        #expect(
            DictationFormatter.format("pass kebab case dry run", style: .clean, options: codeOptions)
                == "Pass dry-run"
        )
        #expect(
            DictationFormatter.format("use foo underscore bar underscore baz", style: .clean, options: codeOptions)
                == "Use foo_bar_baz"
        )
        #expect(
            DictationFormatter.format("declare leading underscore state", style: .clean, options: codeOptions)
                == "Declare _state"
        )
    }

    @Test("Pass ordering: dictionary replacements run before code-symbol joining and lowercase terms stay lowercase")
    func passOrderingAndLowercaseTerms() {
        let vocab = DictationVocabulary(
            terms: ["kubectl", "swift", "AfterwordCore", "PostgreSQL"],
            replacements: [
                DictationReplacement(from: "after word", to: "Afterword"),
                DictationReplacement(from: "post gress", to: "PostgreSQL"),
            ]
        )
        #expect(
            DictationFormatter.format("kubectl apply dash f deployment dot yaml", style: .clean, vocabulary: vocab, options: codeOptions)
                == "kubectl apply -f deployment.yaml"
        )
        #expect(
            DictationFormatter.format("swift test dash dash filter afterwordcore", style: .clean, vocabulary: vocab, options: codeOptions)
                == "swift test --filter AfterwordCore"
        )
        #expect(
            DictationFormatter.format("open docs slash after word dot md", style: .clean, vocabulary: vocab, options: codeOptions)
                == "Open docs/Afterword.md"
        )
        // Project symbols restore both glued and spaced spoken multi-part identifiers in code mode.
        #expect(
            DictationFormatter.format(
                "update dictationpipeline and cloud sync engine in afterword core",
                style: .clean,
                vocabulary: vocab,
                options: codeOptions,
                projectSymbols: ["DictationPipeline", "CloudSyncEngine"]
            ) == "Update DictationPipeline and CloudSyncEngine in AfterwordCore"
        )
        // With preserveLowercaseTerms off, existing behavior capitalizes sentence start.
        #expect(
            DictationFormatter.format("kubectl apply", style: .polished, vocabulary: vocab) == "Kubectl apply."
        )
    }

    @Test("Prose control set: zero false rewrites with codeSymbols enabled")
    func proseControlSet() {
        let cases: [(raw: String, expected: String)] = [
            ("use camel case for variable names", "Use camel case for variable names"),
            ("there is a dot on the map", "There is a dot on the map"),
            ("he took a slash at the ball", "He took a slash at the ball"),
            ("add a dash of salt to the soup", "Add a dash of salt to the soup"),
            ("we grew at the rate of five percent", "We grew at the rate of 5%"),
            ("schedule the meeting for tomorrow at three", "Schedule the meeting for tomorrow at three"),
            ("email john at sign gmail dot com", "Email john@gmail.com"),
        ]
        for item in cases {
            let actual = DictationFormatter.format(item.raw, style: .clean, options: codeOptions)
            #expect(actual == item.expected, "Input: \(item.raw) -> \(actual)")
        }
    }

    @Test("Method and all-capitals project names never take over the English that spells them")
    func projectSymbolsKeepProse() {
        let symbols = ["isAvailable", "roundTrip", "readBack", "deleteEverything", "displayName", "setUp", "RESULT_REVIEW", "CloudSyncEngine"]
        func format(_ raw: String, terms: [String] = []) -> String {
            DictationFormatter.format(
                raw, style: .clean, vocabulary: DictationVocabulary(terms: terms), options: codeOptions,
                projectSymbols: symbols, isCommonWord: { $0 == "setup" }
            )
        }
        for text in ["The model is available on the phone", "Do a round trip test", "Can you read back the last message",
                     "Please delete everything in the scratch folder", "What is the display name of the user",
                     "Send me the result review", "The setup is done"] {
            #expect(format(text) == text)
        }
        // Exact names, type names, and the user's own terms still apply.
        #expect(format("the displayname and result_review in cloud sync engine") == "The displayName and RESULT_REVIEW in CloudSyncEngine")
        #expect(format("check is available and the setup", terms: ["isAvailable", "setUp"]) == "Check isAvailable and the setUp")
    }

    @Test("Mid-sentence insertionText protects dictionary terms, code paths, flags, snake_case, and camelCase")
    func insertionProtection() {
        let alwaysWord: (String) -> Bool = { _ in true }
        let protected = ["Afterword", "SwiftUI"]

        // Normal prose still lowercases mid-sentence.
        #expect(
            DictationFormatter.insertionText(
                for: "Tomorrow morning",
                before: "Let's meet",
                after: nil,
                isWord: alwaysWord,
                protectedTerms: protected
            ) == " tomorrow morning"
        )
        // Protected dictionary terms keep their capital.
        #expect(
            DictationFormatter.insertionText(
                for: "Afterword works offline",
                before: "Because",
                after: nil,
                isWord: alwaysWord,
                protectedTerms: protected
            ) == " Afterword works offline"
        )
        // Code-shaped tokens keep their exact case.
        for token in ["Package.swift", "Docs/decisions.md", "Foo_bar", "--verbose", "DictationPipeline"] {
            let result = DictationFormatter.insertionText(
                for: token,
                before: "Edit",
                after: nil,
                isWord: alwaysWord,
                protectedTerms: protected
            )
            #expect(result == " \(token)", "Expected \(token) preserved, got \(result)")
        }
    }

    @Test("Prompt and terminal profiles enable codeSymbols and preserveLowercaseTerms")
    func promptAndTerminalPipeline() async {
        var prefs = MacDictationPreferences()
        prefs.vocabulary = DictationVocabulary(terms: ["kubectl", "swift"])

        let promptOut = await DictationPipeline.process(DictationPipeline.Input(
            rawText: "swift test dash dash filter dictation in docs slash decisions dot md",
            appBundleID: "com.t3tools.t3code",
            textBefore: nil,
            textAfter: nil,
            preferences: prefs,
            projectSymbols: ["DictationPipeline"]
        ))
        #expect(promptOut.insertionText == "swift test --filter dictation in docs/decisions.md")

        let terminalOut = await DictationPipeline.process(DictationPipeline.Input(
            rawText: "kubectl get pods new line dash dash all",
            appBundleID: "com.apple.Terminal",
            textBefore: nil,
            textAfter: nil,
            preferences: prefs
        ))
        #expect(terminalOut.insertionText == "kubectl get pods --all")
        #expect(!terminalOut.insertionText.contains("\n"))
    }
}

@Suite("Phase 2 Pinned Project Vocabulary Scanner")
struct ProjectVocabularyScannerTests {
    @Test("Multi-part identifier filter accepts code symbols and rejects common single words")
    func multiPartFilter() {
        #expect(ProjectVocabularyScanner.isMultiPartIdentifier("DictationPipeline"))
        #expect(ProjectVocabularyScanner.isMultiPartIdentifier("cloudSyncEngine"))
        #expect(ProjectVocabularyScanner.isMultiPartIdentifier("max_retry_count"))
        #expect(ProjectVocabularyScanner.isMultiPartIdentifier("afterword-core"))
        #expect(ProjectVocabularyScanner.isMultiPartIdentifier("HTTPClient"))

        #expect(!ProjectVocabularyScanner.isMultiPartIdentifier("User"))
        #expect(!ProjectVocabularyScanner.isMultiPartIdentifier("Store"))
        #expect(!ProjectVocabularyScanner.isMultiPartIdentifier("View"))
        #expect(!ProjectVocabularyScanner.isMultiPartIdentifier("main"))
        #expect(!ProjectVocabularyScanner.isMultiPartIdentifier("README"))
        #expect(!ProjectVocabularyScanner.isMultiPartIdentifier("a_b"))
    }

    @Test("Scanner extracts gitignore-respecting multi-part symbols under a separate budget")
    func gitIgnoreAwareScan() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("afterword-scan-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("Sources/Core"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("Generated"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("node_modules/pkg"), withIntermediateDirectories: true)

        try """
        # Ignore generated folder and temp files
        Generated/
        *.tmp.swift
        !Generated/KeepMe.swift
        """.write(to: root.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)

        try """
        public struct CloudSyncEngine {}
        public final class MacDictationController {}
        public struct User {}
        func process_audio_frame() {}
        """.write(to: root.appendingPathComponent("Sources/Core/DictationPipeline.swift"), atomically: true, encoding: .utf8)

        try "struct IgnoredGeneratedType {}".write(
            to: root.appendingPathComponent("Generated/HiddenModel.swift"),
            atomically: true,
            encoding: .utf8
        )
        try "struct ScratchTempType {}".write(
            to: root.appendingPathComponent("Sources/Core/Scratch.tmp.swift"),
            atomically: true,
            encoding: .utf8
        )
        try "export class NodeDependencyType {}".write(
            to: root.appendingPathComponent("node_modules/pkg/index.ts"),
            atomically: true,
            encoding: .utf8
        )

        let result = ProjectVocabularyScanner.scan(folderPaths: [root.path])
        #expect(result.foldersScanned == 1)
        #expect(result.symbols.contains("DictationPipeline"))
        #expect(result.symbols.contains("CloudSyncEngine"))
        #expect(result.symbols.contains("MacDictationController"))
        #expect(result.symbols.contains("process_audio_frame"))
        #expect(!result.symbols.contains("User"))
        #expect(!result.symbols.contains("IgnoredGeneratedType"))
        #expect(!result.symbols.contains("HiddenModel"))
        #expect(!result.symbols.contains("ScratchTempType"))
        #expect(!result.symbols.contains("NodeDependencyType"))

        // Separate budget from DictationVocabulary.maxHints (100).
        let userTerms = (0..<120).map { "UserTerm\($0)" }
        let vocab = DictationVocabulary(terms: userTerms)
        #expect(vocab.recognitionHints.count == DictationVocabulary.maxHints)
        let boosted = vocab.boostingTerms(projectSymbols: result.symbols)
        #expect(boosted.count == DictationVocabulary.maxHints + result.symbols.count)
        #expect(boosted.contains("DictationPipeline"))
    }
}

@Suite("Phase 2 Dictionary and Profile Sync Ledger")
struct DictationSyncLedgerTests {
    @Test("Per-entry term, replacement, and profile tombstones converge deterministically and never resurrect")
    func mergeAndTombstones() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(10)
        let t2 = t0.addingTimeInterval(20)
        let repID = UUID()

        var mac = DictationSyncLedger()
        let dirty1 = mac.reconcileLocal(
            vocabulary: DictationVocabulary(
                terms: ["Afterword", "Kubernetes"],
                replacements: [DictationReplacement(id: repID, from: "post gress", to: "PostgreSQL")]
            ),
            appProfiles: DictationAppProfiles(overrides: ["com.example.ide": .prompt]),
            now: t0
        )
        #expect(dirty1.termKeys.count == 2)
        #expect(dirty1.replacementIDs == [repID])
        #expect(dirty1.profileKeys.count == 1)

        // Clone to iPhone.
        var phone = mac

        // Mac deletes "Kubernetes" at t1.
        let dirty2 = mac.reconcileLocal(
            vocabulary: DictationVocabulary(
                terms: ["Afterword"],
                replacements: [DictationReplacement(id: repID, from: "post gress", to: "PostgreSQL")]
            ),
            appProfiles: DictationAppProfiles(overrides: ["com.example.ide": .prompt]),
            now: t1
        )
        let kubeKey = SyncedDictationTerm.recordKey(for: "Kubernetes")
        #expect(dirty2.termKeys == [kubeKey])
        #expect(mac.terms[kubeKey]?.isDeleted == true)

        // Merge Mac's tombstone into iPhone -> Kubernetes disappears, stale t0 record cannot resurrect it.
        if let tombstone = mac.terms[kubeKey] {
            let appliedTombstone = phone.merge(remoteTerm: tombstone)
            #expect(appliedTombstone)
        }
        #expect(phone.projectedVocabulary().terms == ["Afterword"])
        // Stale copy from t0 does not revive tombstone.
        let stale = SyncedDictationTerm(id: kubeKey, term: "Kubernetes", modifiedAt: t0)
        let appliedStale = phone.merge(remoteTerm: stale)
        #expect(!appliedStale)
        #expect(phone.projectedVocabulary().terms == ["Afterword"])

        // Intentional future re-add at t2 revives it cleanly.
        let readded = SyncedDictationTerm(id: kubeKey, term: "Kubernetes", modifiedAt: t2)
        let appliedReadd = phone.merge(remoteTerm: readded)
        #expect(appliedReadd)
        #expect(phone.projectedVocabulary().terms == ["Afterword", "Kubernetes"])

        // iPhone reconciling with appProfiles: nil never tombstones Mac profiles.
        let phoneDirty = phone.reconcileLocal(vocabulary: phone.projectedVocabulary(), appProfiles: nil, now: t2)
        #expect(phoneDirty.profileKeys.isEmpty)
        #expect(phone.projectedAppProfiles().overrides["com.example.ide"] == .prompt)
    }

    @Test("Applying synced vocabulary to KeyboardPreferences uses targeted updates and keeps unrelated settings")
    func targetedKeyboardProjection() {
        let repID = UUID()
        var ledger = DictationSyncLedger()
        ledger.reconcileLocal(
            vocabulary: DictationVocabulary(
                terms: ["Afterword", "SwiftUI"],
                replacements: [DictationReplacement(id: repID, from: "after word", to: "Afterword")]
            )
        )

        var kb = KeyboardPreferences(
            style: .casual,
            captureMode: .warmSessionOnly,
            warmDuration: .oneHour,
            autocorrect: false,
            swipeTyping: false,
            vocabulary: DictationVocabulary(terms: ["OldTerm"])
        )
        ledger.applyVocabulary(to: &kb)

        #expect(kb.vocabulary.terms == ["Afterword", "SwiftUI"])
        #expect(kb.vocabulary.replacements == [DictationReplacement(id: repID, from: "after word", to: "Afterword")])
        // Unrelated keyboard settings untouched!
        #expect(kb.style == .casual)
        #expect(kb.captureMode == .warmSessionOnly)
        #expect(kb.warmDuration == .oneHour)
        #expect(kb.autocorrect == false)
        #expect(kb.swipeTyping == false)
    }
}
