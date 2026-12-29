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

        // Data files neither count nor are named: they come first by name and would use up the limit below.
        for number in 0..<5 {
            try "{}".write(to: root.appendingPathComponent("BigDataFile\(number).json"), atomically: true, encoding: .utf8)
        }

        let result = ProjectVocabularyScanner.scan(folderPaths: [root.path], maxFilesPerFolder: 2)
        #expect(result.scannedFiles == 1)
        #expect(!result.symbols.contains("BigDataFile0"))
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

private extension SyncedDictationEntry {
    var isDeleted: Bool { value == nil }
}

private extension DictationSyncLedger {
    func projectedVocabulary() -> DictationVocabulary {
        var vocabulary = DictationVocabulary()
        for entry in entries.values {
            if case .term(let term)? = entry.value { vocabulary.terms.append(term) }
            if case .replacement(let from, let to)? = entry.value, let id = UUID(uuidString: String(entry.id.dropFirst(5))) {
                vocabulary.replacements.append(DictationReplacement(id: id, from: from, to: to))
            }
        }
        return vocabulary.alphabetized()
    }

    func projectedAppProfiles() -> DictationAppProfiles {
        var profiles = DictationAppProfiles()
        for entry in entries.values {
            if case .profile(let bundleID, let profile)? = entry.value { profiles.overrides[bundleID] = profile }
        }
        return profiles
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
        #expect(dirty1 == [
            SyncedDictationEntry.termID("Afterword"), SyncedDictationEntry.termID("Kubernetes"),
            SyncedDictationEntry.replacementID(repID), SyncedDictationEntry.profileID("com.example.ide")
        ])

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
        let kubeKey = SyncedDictationEntry.termID("Kubernetes")
        #expect(dirty2 == [kubeKey])
        #expect(mac.entries[kubeKey]?.isDeleted == true)

        // Merge Mac's tombstone into iPhone -> Kubernetes disappears, stale t0 record cannot resurrect it.
        if let tombstone = mac.entries[kubeKey] {
            let appliedTombstone = phone.merge(tombstone)
            #expect(appliedTombstone)
        }
        #expect(phone.projectedVocabulary().terms == ["Afterword"])
        // Stale copy from t0 does not revive tombstone.
        let stale = SyncedDictationEntry(id: kubeKey, value: .term("Kubernetes"), modifiedAt: t0)
        let appliedStale = phone.merge(stale)
        #expect(!appliedStale)
        #expect(phone.projectedVocabulary().terms == ["Afterword"])

        // Intentional future re-add at t2 revives it cleanly.
        let readded = SyncedDictationEntry(id: kubeKey, value: .term("Kubernetes"), modifiedAt: t2)
        let appliedReadd = phone.merge(readded)
        #expect(appliedReadd)
        #expect(phone.projectedVocabulary().terms == ["Afterword", "Kubernetes"])

        // iPhone reconciling with appProfiles: nil never tombstones Mac profiles.
        let phoneDirty = phone.reconcileLocal(vocabulary: phone.projectedVocabulary(), appProfiles: nil, now: t2)
        #expect(!phoneDirty.contains(SyncedDictationEntry.profileID("com.example.ide")))
        #expect(phone.projectedAppProfiles().overrides["com.example.ide"] == .prompt)
    }

    @Test("Entries saved at the same moment settle on the same one on both devices, whatever kind they are")
    func equalTimestampsConverge() {
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        let rule = SyncedDictationEntry.replacementID(UUID()), app = SyncedDictationEntry.profileID("com.example.chat")
        func profile(_ profile: DictationAppProfile, _ bundleID: String = "com.example.chat") -> DictationValue { .profile(bundleID: bundleID, profile) }
        let ties: [(id: String, values: [DictationValue?])] = [
            (SyncedDictationEntry.termID("swiftui"), [.term("SwiftUI"), .term("swiftui"), nil]),
            (rule, [.replacement(from: "after word", to: "Afterword"), .replacement(from: "after word", to: "afterword"),
                    .replacement(from: "afterward", to: "Afterword"), nil]),
            (app, [profile(.prompt), profile(DictationAppProfile(style: .casual)), profile(DictationAppProfile(style: .casual, endsWithPeriod: false)),
                   profile(.prompt, "com.Example.Chat"), nil]),
        ]
        for (id, values) in ties {
            let entries = values.map { SyncedDictationEntry(id: id, value: $0, modifiedAt: at) }
                + (id == app ? [SyncedDictationEntry(id: id, value: nil, modifiedAt: at, bundleID: "com.example.chat")] : [])
            for a in entries {
                for b in entries {
                    #expect(a.merged(with: b) == b.merged(with: a))
                    if a.value == nil || b.value == nil { #expect(a.merged(with: b).value == nil) }
                    for c in entries { #expect(a.merged(with: b).merged(with: c) == a.merged(with: b.merged(with: c))) }
                }
            }
        }
    }

    @Test("Applying synced vocabulary to KeyboardPreferences uses targeted updates and keeps unrelated settings")
    func targetedKeyboardProjection() {
        let repID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var ledger = DictationSyncLedger()
        ledger.reconcileLocal(vocabulary: DictationVocabulary(terms: ["OldTerm"]), now: t0)
        for term in ["Afterword", "SwiftUI"] {
            ledger.merge(SyncedDictationEntry(id: SyncedDictationEntry.termID(term), value: .term(term), modifiedAt: t0))
        }
        ledger.merge(SyncedDictationEntry(id: SyncedDictationEntry.replacementID(repID), value: .replacement(from: "after word", to: "Afterword"), modifiedAt: t0))
        let deletedAt = t0.addingTimeInterval(10)
        ledger.merge(SyncedDictationEntry(id: SyncedDictationEntry.termID("OldTerm"), value: nil, modifiedAt: deletedAt))

        var kb = KeyboardPreferences(
            style: .casual,
            autocorrect: false,
            swipeTyping: false,
            vocabulary: DictationVocabulary(terms: ["OldTerm"])
        )
        ledger.applyVocabulary(to: &kb)

        #expect(kb.vocabulary.terms == ["Afterword", "SwiftUI"])
        #expect(kb.vocabulary.replacements == [DictationReplacement(id: repID, from: "after word", to: "Afterword")])
        // Unrelated keyboard settings untouched!
        #expect(kb.style == .casual)
        #expect(kb.autocorrect == false)
        #expect(kb.swipeTyping == false)
    }

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func remote(_ term: String, at date: Date, deleted: Bool = false) -> SyncedDictationEntry {
        SyncedDictationEntry(id: SyncedDictationEntry.termID(term), value: deleted ? nil : .term(term), modifiedAt: date)
    }

    @Test("A word and replacement the ledger never saw survive a remote change and are recorded, not removed")
    func unsyncedLocalEntriesSurviveRemoteChange() {
        let replacement = DictationReplacement(from: "med ved", to: "Medved")
        var phone = DictationSyncLedger()
        phone.reconcileLocal(vocabulary: DictationVocabulary(terms: ["Afterword"]), now: t0)

        // The keyboard adds entries while the app isn't running, then a Mac's change is fetched.
        var kb = KeyboardPreferences(vocabulary: DictationVocabulary(terms: ["Afterword", "Medvedovsky"], replacements: [replacement]))
        phone.merge(remote("Parakeet", at: t0.addingTimeInterval(10)))
        phone.applyVocabulary(to: &kb)
        #expect(kb.vocabulary.terms == ["Afterword", "Medvedovsky", "Parakeet"])
        #expect(kb.vocabulary.replacements == [replacement])

        let dirty = phone.reconcileLocal(vocabulary: kb.vocabulary, now: t0.addingTimeInterval(20))
        #expect(dirty == [SyncedDictationEntry.termID("Medvedovsky"), SyncedDictationEntry.replacementID(replacement.id)])
        #expect(phone.projectedVocabulary().terms == ["Afterword", "Medvedovsky", "Parakeet"])
    }

    @Test("A synced word the preferences don't show yet is not a deletion; add then remove still is")
    func unprojectedWordsAreNotDeletions() {
        let key = SyncedDictationEntry.termID("Parakeet")
        var phone = DictationSyncLedger()
        phone.reconcileLocal(vocabulary: DictationVocabulary(terms: ["Afterword"]), now: t0)
        phone.merge(remote("Parakeet", at: t0.addingTimeInterval(10)))

        // The app's own preferences signal arrives with the vocabulary from before that word.
        var kb = KeyboardPreferences(vocabulary: DictationVocabulary(terms: ["Afterword"]))
        #expect(phone.reconcileLocal(vocabulary: kb.vocabulary, now: t0.addingTimeInterval(20)).isEmpty)
        #expect(phone.entries[key]?.isDeleted == false)

        phone.applyVocabulary(to: &kb)
        #expect(kb.vocabulary.terms == ["Afterword", "Parakeet"])
        #expect(phone.reconcileLocal(vocabulary: kb.vocabulary, now: t0.addingTimeInterval(30)).isEmpty)

        kb.removeTerms(["Parakeet"])
        #expect(phone.reconcileLocal(vocabulary: kb.vocabulary, now: t0.addingTimeInterval(40)) == [key])
        #expect(phone.entries[key]?.isDeleted == true)

        kb.addTerm("Nemotron")
        #expect(phone.reconcileLocal(vocabulary: kb.vocabulary, now: t0.addingTimeInterval(50)).count == 1)
        kb.removeTerms(["Nemotron"])
        #expect(phone.reconcileLocal(vocabulary: kb.vocabulary, now: t0.addingTimeInterval(60)).count == 1)
        #expect(phone.projectedVocabulary().terms == ["Afterword"])
    }

    @Test("A second copy taking the ledger over adds only what changed in it, and brings no deleted word back")
    func takeoverFromAnotherCopy() {
        func key(_ term: String) -> String { SyncedDictationEntry.termID(term) }
        let launched = DictationVocabulary(terms: ["Afterword", "Kubernetes", "SwiftUI", "NeverSynced"])
        var ledger = DictationSyncLedger()
        ledger.reconcileLocal(vocabulary: DictationVocabulary(terms: ["Afterword", "Kubernetes", "SwiftUI"]), now: t0)
        // While the copy waited, the owner took a remote deletion and a remote word, and saved its base.
        ledger.merge(remote("Kubernetes", at: t0.addingTimeInterval(10), deleted: true))
        ledger.merge(remote("PostgreSQL", at: t0.addingTimeInterval(10)))
        ledger.matchBase(vocabulary: DictationVocabulary(terms: ["Afterword", "SwiftUI", "PostgreSQL"]))

        // Here the user added one word and removed another.
        var local = DictationVocabulary(terms: ["Afterword", "Kubernetes", "NeverSynced", "Xcode"])
        ledger.rebase(onto: launched, appProfiles: DictationAppProfiles(overrides: [:]))
        let dirty = ledger.reconcileLocal(vocabulary: local, now: t0.addingTimeInterval(20))
        #expect(dirty == [key("SwiftUI"), key("NeverSynced"), key("Xcode")])
        ledger.applyVocabulary(to: &local)
        #expect(Set(local.terms) == ["Afterword", "NeverSynced", "PostgreSQL", "Xcode"])
        #expect(ledger.entries[key("Kubernetes")]?.isDeleted == true)
        #expect(ledger.entries[key("SwiftUI")]?.isDeleted == true)
    }

    @Test("A Mac launching with older saved preferences takes the ledger's words and undoes nothing")
    func launchWithStalePreferences() {
        let stale = DictationVocabulary(terms: ["Kubernetis", "darko"])
        var ledger = DictationSyncLedger()
        ledger.reconcileLocal(vocabulary: stale, now: t0)
        // Deleted and respelled on another device, and shown here.
        ledger.merge(remote("Kubernetis", at: t0.addingTimeInterval(10), deleted: true))
        ledger.merge(remote("DARKO", at: t0.addingTimeInterval(10)))
        ledger.matchBase(vocabulary: DictationVocabulary(terms: ["DARKO"]))

        // A second copy then saved the dictionary it had started with over this one's.
        var local = stale
        ledger.rebase(onto: stale, appProfiles: DictationAppProfiles(overrides: [:]))
        #expect(ledger.reconcileLocal(vocabulary: local, now: t0.addingTimeInterval(20)).isEmpty)
        ledger.applyVocabulary(to: &local)
        #expect(local.terms == ["DARKO"])
    }

    @Test("A remote deletion waiting to be shown isn't undone; adding the word again after it brings it back")
    func remoteDeletionThenLocalReadd() {
        let key = SyncedDictationEntry.termID("Kubernetes")
        var phone = DictationSyncLedger()
        var kb = KeyboardPreferences(vocabulary: DictationVocabulary(terms: ["Afterword", "Kubernetes"]))
        phone.reconcileLocal(vocabulary: kb.vocabulary, now: t0)
        let deletedAt = t0.addingTimeInterval(1_000)
        phone.merge(remote("Kubernetes", at: deletedAt, deleted: true))

        #expect(phone.reconcileLocal(vocabulary: kb.vocabulary, now: t0.addingTimeInterval(20)).isEmpty)
        phone.applyVocabulary(to: &kb)
        #expect(kb.vocabulary.terms == ["Afterword"])
        phone.matchBase(vocabulary: kb.vocabulary)

        // Added again by the keyboard, on a clock behind the Mac's: it still beats the tombstone.
        kb.addTerm("kubernetes")
        phone.applyVocabulary(to: &kb)
        #expect(kb.vocabulary.terms == ["Afterword", "kubernetes"])
        #expect(phone.reconcileLocal(vocabulary: kb.vocabulary, now: t0.addingTimeInterval(30)) == [key])
        #expect(phone.entries[key]?.value == .term("kubernetes"))
        #expect(phone.entries[key].map { $0.modifiedAt > deletedAt } == true)
    }

    @Test("A deletion made here but not recorded yet isn't put back by a remote change")
    func unrecordedLocalDeletionStays() {
        var ledger = DictationSyncLedger()
        ledger.reconcileLocal(vocabulary: DictationVocabulary(terms: ["Afterword", "SwiftUI"]), now: t0)
        ledger.merge(remote("Parakeet", at: t0.addingTimeInterval(10)))

        var vocabulary = DictationVocabulary(terms: ["Afterword"])
        ledger.applyVocabulary(to: &vocabulary)
        #expect(vocabulary.terms == ["Afterword", "Parakeet"])
        ledger.matchBase(vocabulary: vocabulary)
        #expect(ledger.reconcileLocal(vocabulary: vocabulary, now: t0.addingTimeInterval(20))
            == [SyncedDictationEntry.termID("SwiftUI")])
    }

    @Test("A ledger from an older build has no base: local words are only added until the first match")
    func olderLedgerWithoutBase() throws {
        var older = DictationSyncLedger()
        older.merge(remote("Afterword", at: t0))
        older.merge(remote("Parakeet", at: t0))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ledger-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try older.save(to: url)
        #expect(try !String(contentsOf: url, encoding: .utf8).contains("base"))

        var ledger = DictationSyncLedger.load(from: url)
        #expect(ledger == older)
        var vocabulary = DictationVocabulary(terms: ["afterword", "Medvedovsky"])
        #expect(ledger.reconcileLocal(vocabulary: vocabulary, now: t0.addingTimeInterval(10))
            == [SyncedDictationEntry.termID("Medvedovsky")])
        ledger.applyVocabulary(to: &vocabulary)
        #expect(vocabulary.terms == ["Afterword", "Medvedovsky", "Parakeet"])
        ledger.matchBase(vocabulary: vocabulary)
        try ledger.save(to: url)

        // From then on a deletion is one, across a relaunch too.
        var relaunched = DictationSyncLedger.load(from: url)
        #expect(relaunched == ledger)
        vocabulary.terms.removeAll { $0 == "Parakeet" }
        #expect(relaunched.reconcileLocal(vocabulary: vocabulary, now: t0.addingTimeInterval(20))
            == [SyncedDictationEntry.termID("Parakeet")])
    }

    @Test("The ledger file keeps the released builds' format, so a device can go back to one and lose nothing")
    func releasedFileFormat() throws {
        // Saved by e34bfcc: Parakeet, a replacement and a profile deleted here; Kubernetes deleted elsewhere, still in the base.
        let saved = Data(#"""
        {
          "terms": {
            "dterm-94abcb2d2773df65": {"id": "dterm-94abcb2d2773df65", "term": "", "modifiedAt": "2026-12-22T00:40:20.125Z", "deletedAt": "2026-12-22T00:40:20.125Z"},
            "dterm-b63400e30ca13316": {"id": "dterm-b63400e30ca13316", "term": "SwiftUI", "modifiedAt": "2026-12-22T00:40:00.125Z"},
            "dterm-ea6f44352cee3ddf": {"id": "dterm-ea6f44352cee3ddf", "term": "", "modifiedAt": "2026-12-22T00:40:10.125Z", "deletedAt": "2026-12-22T00:40:10.125Z"}
          },
          "replacements": [
            "7D3F0C52-9A41-4E0B-8C6E-2F5B1A90D3E4",
            {"id": "7D3F0C52-9A41-4E0B-8C6E-2F5B1A90D3E4", "from": "post gress", "to": "PostgreSQL", "modifiedAt": "2026-12-22T00:40:00.125Z"},
            "1B9E6A70-3C2D-4F58-A1B7-60C4D8E2F913",
            {"id": "1B9E6A70-3C2D-4F58-A1B7-60C4D8E2F913", "from": "", "to": "", "modifiedAt": "2026-12-22T00:40:10.125Z", "deletedAt": "2026-12-22T00:40:10.125Z"}
          ],
          "appProfiles": {
            "dprof-52c2236cd7ac7db7": {"id": "dprof-52c2236cd7ac7db7", "bundleID": "com.example.ide", "modifiedAt": "2026-12-22T00:40:00.125Z",
              "profile": {"style": "clean", "endsWithPeriod": false, "flattensNewlines": false, "codeSymbols": true, "preserveLowercaseTerms": true}},
            "dprof-65d03ed62b889ad9": {"id": "dprof-65d03ed62b889ad9", "bundleID": "com.example.chat", "modifiedAt": "2026-12-22T00:40:10.125Z", "deletedAt": "2026-12-22T00:40:10.125Z"}
          },
          "base": {
            "terms": {"dterm-94abcb2d2773df65": "Kubernetes", "dterm-b63400e30ca13316": "SwiftUI"},
            "replacements": ["7D3F0C52-9A41-4E0B-8C6E-2F5B1A90D3E4", {"id": "7D3F0C52-9A41-4E0B-8C6E-2F5B1A90D3E4", "from": "post gress", "to": "PostgreSQL"}],
            "appProfiles": {"dprof-52c2236cd7ac7db7": {"style": "clean", "endsWithPeriod": false, "flattensNewlines": false, "codeSymbols": true, "preserveLowercaseTerms": true}}
          }
        }
        """#.utf8)
        /// Replacements, keyed by UUID, are one list in any order.
        func content(_ json: Data) throws -> NSDictionary {
            var file = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
            file["replacements"] = NSSet(array: try #require(file["replacements"] as? [Any]))
            return file as NSDictionary
        }
        let folder = TemporaryFolder(), url = folder.url.appendingPathComponent("DictationSyncLedger.json")
        try saved.write(to: url)
        var ledger = DictationSyncLedger.load(from: url)
        try ledger.save(to: url)
        #expect(try content(Data(contentsOf: url)) == content(saved))

        #expect(ledger.entries.count == 7 && ledger.base?.count == 4)
        #expect(ledger.projectedVocabulary().terms == ["SwiftUI"])
        #expect(ledger.projectedVocabulary().replacements.map(\.to) == ["PostgreSQL"])
        #expect(ledger.projectedAppProfiles().overrides == ["com.example.ide": .prompt])
        var shown = DictationVocabulary(terms: ["Kubernetes", "SwiftUI"], replacements: ledger.projectedVocabulary().replacements)
        #expect(ledger.reconcileLocal(vocabulary: shown, appProfiles: ledger.projectedAppProfiles(), now: t0).isEmpty)
        ledger.applyVocabulary(to: &shown)
        #expect(shown.terms == ["SwiftUI"])
    }

    @Test("Words missing at launch are put back, not deleted everywhere")
    func missingAtLaunchIsRestored() {
        let replacement = DictationReplacement(from: "after word", to: "Afterword")
        let known = DictationVocabulary(terms: ["Afterword", "SwiftUI"], replacements: [replacement])
        var ledger = DictationSyncLedger()
        ledger.reconcileLocal(vocabulary: known, appProfiles: DictationAppProfiles(overrides: ["com.example.ide": .prompt]), now: t0)

        // The preferences were reset while the app wasn't running.
        var vocabulary = DictationVocabulary(terms: ["Medvedovsky"])
        var profiles = DictationAppProfiles()
        ledger.forgetMissingFromBase(vocabulary: vocabulary, appProfiles: profiles)
        let dirty = ledger.reconcileLocal(vocabulary: vocabulary, appProfiles: profiles, now: t0.addingTimeInterval(10))
        #expect(dirty == [SyncedDictationEntry.termID("Medvedovsky")])
        ledger.applyVocabulary(to: &vocabulary)
        ledger.applyAppProfiles(to: &profiles)
        #expect(vocabulary.alphabetized() == DictationVocabulary(terms: ["Afterword", "Medvedovsky", "SwiftUI"], replacements: [replacement]))
        #expect(profiles.overrides == ["com.example.ide": .prompt])
    }

    @Test("Replacements and per-app profiles follow the same three-way rules as terms")
    func replacementsAndProfilesThreeWay() {
        let mine = DictationReplacement(from: "post gress", to: "Postgres")
        let theirs = UUID()
        var vocabulary = DictationVocabulary(replacements: [mine])
        var profiles = DictationAppProfiles(overrides: ["com.example.ide": .prompt])
        var mac = DictationSyncLedger()
        mac.reconcileLocal(vocabulary: vocabulary, appProfiles: profiles, now: t0)

        // Another Mac's replacement and profile, merged but not shown yet, are not deletions here.
        mac.merge(SyncedDictationEntry(id: SyncedDictationEntry.replacementID(theirs), value: .replacement(from: "after word", to: "Afterword"), modifiedAt: t0))
        mac.merge(SyncedDictationEntry(id: SyncedDictationEntry.profileID("com.example.chat"), value: .profile(bundleID: "com.example.chat", .chat), modifiedAt: t0))
        vocabulary.replacements[0].to = "PostgreSQL"
        let edited = mac.reconcileLocal(vocabulary: vocabulary, appProfiles: profiles, now: t0.addingTimeInterval(10))
        #expect(edited == [SyncedDictationEntry.replacementID(mine.id)])
        #expect(mac.projectedVocabulary().replacements.first { $0.id == mine.id }?.to == "PostgreSQL")

        mac.applyVocabulary(to: &vocabulary)
        mac.applyAppProfiles(to: &profiles)
        #expect(Set(vocabulary.replacements.map(\.to)) == ["PostgreSQL", "Afterword"])
        #expect(profiles.overrides == ["com.example.ide": .prompt, "com.example.chat": .chat])
        mac.matchBase(vocabulary: vocabulary, appProfiles: profiles)

        // Once shown, removing them is a deletion.
        vocabulary.replacements.removeAll { $0.id == theirs }
        profiles.overrides["com.example.chat"] = nil
        let removed = mac.reconcileLocal(vocabulary: vocabulary, appProfiles: profiles, now: t0.addingTimeInterval(20))
        #expect(removed == [SyncedDictationEntry.replacementID(theirs), SyncedDictationEntry.profileID("com.example.chat")])
        #expect(mac.projectedVocabulary().replacements.map(\.to) == ["PostgreSQL"])
        #expect(mac.projectedAppProfiles().overrides == ["com.example.ide": .prompt])
        // Older builds take a profile's deletion only with its app named.
        #expect(mac.entries[SyncedDictationEntry.profileID("com.example.chat")]?.bundleID == "com.example.chat")
    }
}
