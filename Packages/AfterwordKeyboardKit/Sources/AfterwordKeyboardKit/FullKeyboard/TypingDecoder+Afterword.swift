import CoreGraphics
import Foundation

/// Afterword's surgical, isolated extensions to Hex's `TypingDecoder`:
/// 1. Guarded exact 2-word missed-space recovery (`applyAfterwordExactTwoWordSplit`) for everyday
///    adjacent English word pairs whose combined LM cost sits between Hex's strict 16.67-nat
///    threshold and 20.0 nats (auto-split) / 24.0 nats (strip-only), while preserving technical,
///    brand, and compound literal tokens.
/// 2. Bounded diagonal-neighbor retry (`applyAfterwordDiagonalRetry`) when the standard 48-beam,
///    9.0-nat spatial search returns zero readings on an unknown 4–12 letter word (recovering
///    row-staggered diagonal slips like `bepow` → `below` without loosening global thresholds).
/// 3. Missed space onto the bottom row with a slip beside it (`afterwordBottomRowSplit`, CBT-36),
///    and the short-prefix guard on splits (`afterwordBeginsLongerWord`, CBT-36).
/// 4. The deeper candidate list the typing log and the replay bench read (`afterwordCandidates`,
///    CBT-177); not in Distribution builds.
extension TypingDecoder {
    /// Compound, developer, slang, and brand tokens that are not in `en.hextm` / `en.valid` /
    /// `UITextChecker` and must never be split into two words by exact 2-word recovery.
    static let afterwordCompoundAllowlist: Set<String> = [
        // Hex false-correction-traps & common dev/CLI compounds
        "backpressure", "checksum", "checksums", "cronjob", "cronjobs", "lockfile", "lockfiles",
        "spinlock", "spinlocks", "subagent", "subagents", "webhook", "webhooks", "worktree", "worktrees",
        "dockerfile", "staticlib", "tsconfig", "duckdb", "oxlint", "vitest", "nextest", "rustup",
        "xcodegen", "workerd", "lowkey", "afterword", "makefile", "keychain", "codebase", "hotfix",
        "rollback", "failover", "backfill", "deadlock", "livelock", "bitmask", "bytecodes", "sidecar",
        "monorepo", "turborepo", "webpack", "esbuild", "sqlite", "postgres", "supabase", "tailscale",
        "wireguard", "homebrew", "cloudkit", "swiftui", "coreml", "whisperkit", "testflight", "appstore",
        "macbook", "airpods", "imessage", "facetime", "watchos", "macos", "ipados", "visionos", "carplay",
        "livekit", "langchain", "openai", "anthropic", "deepseek", "perplexity", "midjourney", "huggingface",
        "posthog", "datadog", "sentry", "cloudflare", "vercel", "netlify", "github", "gitlab", "bitbucket",
        "whatsapp", "youtube", "linkedin", "substack", "tiktok", "chatgpt", "doordash", "instacart",
        "grubhub", "airbnb", "stubhub", "ticketmaster", "blackrock", "jpmorgan", "citibank", "coinbase",
        "paypal", "cashapp", "shopify", "snowflake", "palantir", "crowdstrike",
        // Everyday product/app/UI/dev compounds
        "onedrive", "icloud", "lightroom", "robinhood", "todos", "dotfiles", "gitignore", "gitconfig",
        "precommit", "postcommit", "changelog", "roadmap", "benchmark", "benchmarks", "flamegraph",
        "heapdump", "coredump", "stacktrace", "backtrace", "segfault", "nullptr", "typecheck", "typechecker",
        "hotreload", "autosave", "autofill", "autocorrect", "autosuggest", "autocomplete", "autoscroll",
        "autoplay", "autoscale", "quickstart", "walkthrough", "dropdown", "tooltip", "checkbox", "textbox",
        "sidebar", "toolbar", "navbar", "topbar", "bottombar", "statusbar", "scrollbar", "titlebar",
        "menubar", "searchbar", "trackpad", "touchpad", "touchbar", "touchscreen", "screenshot", "screenshots",
        "screencast", "livestream", "webcast", "newsletter", "whitepaper", "datasheet", "timesheet",
        "spreadsheet", "worksheet", "playbook", "runbook", "handbook", "notebook", "cookbook", "storybook",
        "yearbook", "textbook", "serviceworker", "stylesheet", "keyframes", "placeholder", "timestamp",
        "timestamps", "namespace", "namespaces", "filename", "filenames", "filepath", "filepaths",
        "hostname", "hostnames", "username", "usernames", "password", "passwords", "passkey", "passkeys",
        "endpoint", "endpoints", "callback", "callbacks", "middleware", "plaintext", "ciphertext",
        "metadata", "subcommand", "subcommands", "docstring", "docstrings", "codepoint", "codepoints",
        "bitfield", "bitfields", "symlink", "symlinks", "hardlink", "hardlinks", "ramdisk", "swapfile",
        "workday", "weekday", "weekend", "payday", "birthday", "deadline", "timeline", "baseline",
        "pipeline", "guideline", "headline", "byline", "sideline", "lifeline", "skyline", "outline",
        "inline", "offline", "online", "uptime", "downtime", "runtime", "compiletime", "buildtime",
        "realtime", "overtime", "parttime", "fulltime", "sometime", "anytime", "lifetime", "daytime",
        "nighttime", "meantime", "bedtime", "lunchtime", "showtime", "halftime", "primetime", "longtime",
        "firsttime", "onetime", "someday", "everyday", "midnight", "midday", "daylight", "sunlight",
        "moonlight", "starlight", "spotlight", "highlight", "backlight", "headlight", "taillight",
        "flashlight", "nightlight", "skylight", "twilight", "limelight", "stoplight", "greenlight",
        "redlight", "gaslight", "lowlight", "playgrounds", "microbench", "microbenchmarks",
    ]

    /// CBT-36 (DEC-21 Option 2): two words around a bottom-row tap read as the space the thumb
    /// missed ("thenkeybord" -> "the keyboard", "thenautocorect" -> "the autocorrect"): the tap
    /// lies over the space bar, and one of the words is one slip (a letter dropped, added or two
    /// swapped) from what was typed. Slips only in words of four letters or more; the word
    /// either side is otherwise read as typed (substitutions only). Two words read exactly as
    /// typed are `splitReadings`' and the exact split's, unless the tap sat low on its key, below
    /// the row's centre: then they're read here too. `missedSpaceReading` weighs the result
    /// against the unknown run like its other readings (`affordable`).
    func afterwordBottomRowSplit(_ costs: [[Double]], taps: [CGPoint], letters: [UInt8], keys: Keys, prev: Int?) -> Reading? {
        let n = letters.count
        guard parameters.bottomRowSlipSplits, n >= 6, let bar = keys.space, bar.width > 0 else { return nil }
        let slack = keys.pitch.width / 2
        let never = neverSuggest
        var best: Reading?
        for k in 2..<(n - 2) {
            let tap = taps[k]
            guard tap.x >= bar.minX - slack, tap.x <= bar.maxX + slack else { continue }
            let low = tap.y > keys.bottomRowY
            let extra: Double
            if low {
                extra = parameters.spaceOmissionCost
            } else if let cost = spaceCost(of: tap, keys: keys) {
                extra = cost
            } else {
                continue
            }
            let left = 0..<k, right = (k + 1)..<n
            func asTyped(_ range: Range<Int>) -> [(Int, Double)] {
                search(model, costs, range: range, limit: 3, maxEdits: 0, skipping: never.words).filter { canStandAlone($0.0) }
            }
            func slipped(_ range: Range<Int>, besides typed: [(Int, Double)]) -> [(Int, Double)] {
                guard range.count >= 4 else { return [] }
                let plain = Set(typed.map(\.0))
                return search(model, costs, range: range, limit: 3, maxEdits: 1, skipping: never.words)
                    .filter { !plain.contains($0.0) && model.length($0.0) >= 4 && canStandAlone($0.0) }
            }
            // The slipped side is searched only when the other reads as typed: a pair needs both.
            let leftTyped = asTyped(left)
            let rightTyped = asTyped(right)
            guard !leftTyped.isEmpty || !rightTyped.isEmpty else { continue }
            var pairs: [((Int, Double), (Int, Double))] = []
            if !leftTyped.isEmpty {
                for r in slipped(right, besides: rightTyped) { pairs += leftTyped.map { ($0, r) } }
            }
            if !rightTyped.isEmpty {
                for l in slipped(left, besides: leftTyped) { pairs += rightTyped.map { (l, $0) } }
            }
            if low { for l in leftTyped { pairs += rightTyped.map { (l, $0) } } }
            guard !pairs.isEmpty else { continue }
            for ((l, ls), (r, rs)) in pairs where !never.follows(l, after: prev) && !never.follows(r, after: l) {
                let cost = ls + parameters.lmWeight * lmCost(l, after: prev)
                    + rs + parameters.lmWeight * lmCost(r, after: l) + extra
                if best.map({ cost < $0.cost }) ?? true {
                    best = Reading(text: model.word(l) + " " + model.word(r), cost: cost)
                }
            }
        }
        // `missedSpaceReading` sets this against two words spelled exactly as typed, every tap a
        // letter ("meetingnotes" is "meeting notes", not "meeting toes"): `afterwordExactPairCost`.
        return best
    }

    /// The cheapest reading of all of `letters` as two words spelled exactly as typed.
    func afterwordExactPairCost(_ costs: [[Double]], letters: [UInt8], prev: Int?) -> Double? {
        let n = letters.count
        guard n >= 4 else { return nil }
        var spatial = 0.0
        for i in 0..<n { spatial += costs[i][Int(letters[i])] }
        var best: Double?
        for k in 2...(n - 2) {
            guard let left = model.index(ofCodes: Array(letters[0..<k])),
                  let right = model.index(ofCodes: Array(letters[k..<n])),
                  canStandAlone(left), canStandAlone(right),
                  !neverSuggest.words.contains(left), !neverSuggest.words.contains(right),
                  !neverSuggest.follows(left, after: prev), !neverSuggest.follows(right, after: left) else { continue }
            let cost = spatial + parameters.lmWeight * (lmCost(left, after: prev) + lmCost(right, after: left))
                + parameters.spaceOmissionCost
            if best.map({ cost < $0 }) ?? true { best = cost }
        }
        return best
    }

    /// CBT-36 (DEC-21 Option 3): whether `letters` begin a longer word of the model's (at least
    /// two letters longer): "beauti" of "beautiful".
    func afterwordBeginsLongerWord(_ letters: [UInt8]) -> Bool {
        var lo = 0, hi = model.wordCount
        for (depth, code) in letters.enumerated() {
            (lo, hi) = model.narrow(lo, hi, depth: depth, byte: Int(code))
            guard lo < hi else { return false }
        }
        for word in lo..<min(hi, lo + 64) where model.length(word) >= letters.count + 2 {
            return true
        }
        return false
    }

    /// Guarded exact 2-word missed-space recovery on unknown English tokens (`len >= 6`).
    ///
    /// Hex's default `splitReadings` only auto-splits pairs with `lm1 + lm2 <= 16.67` nats, which
    /// leaves ~52% of everyday English pairs unsplit (`typingerrors`, `applekeyboard`, `missedspace`,
    /// `lunchtomorrow`, `quickquestion`). This helper rescues exact 2-word splits up to `20.0` nats
    /// (auto) / `24.0` nats (strip-only) while enforcing strict compound/frequency/margin guardrails.
    func applyAfterwordExactTwoWordSplit(
        typed: String,
        costs: [[Double]],
        letters: [UInt8],
        prev: Int?,
        replacement: inout String?,
        readings: inout [Reading]
    ) {
        let lower = typed.lowercased()
        let n = letters.count
        guard n >= 6, !Self.afterwordCompoundAllowlist.contains(lower) else { return }

        struct Candidate {
            let left: Int
            let right: Int
            let text: String
            let lmSum: Double
            let totalCost: Double
        }

        var spatial = 0.0
        for i in 0..<n { spatial += costs[i][Int(letters[i])] }

        var candidates: [Candidate] = []
        for k in 2...(n - 2) {
            guard let left = model.index(ofCodes: Array(letters[0..<k])),
                  let right = model.index(ofCodes: Array(letters[k..<n])),
                  canStandAlone(left), canStandAlone(right),
                  !neverSuggest.words.contains(left), !neverSuggest.words.contains(right),
                  !neverSuggest.follows(left, after: prev),
                  !neverSuggest.follows(right, after: left) else { continue }
            let lmSum = lmCost(left, after: prev) + lmCost(right, after: left)
            guard lmSum <= 24.5 else { continue }
            let totalCost = spatial + parameters.lmWeight * lmSum + parameters.spaceOmissionCost
            let text = model.word(left) + " " + model.word(right)
            candidates.append(Candidate(left: left, right: right, text: text, lmSum: lmSum, totalCost: totalCost))
        }
        guard !candidates.isEmpty else { return }
        candidates.sort { $0.totalCost < $1.totalCost }
        let best = candidates[0]
        let reading = Reading(text: best.text, cost: best.totalCost)

        // Never override a strictly cheaper different single-word reading that only missed auto-margin.
        if let existingBest = readings.first,
           existingBest.text.lowercased() != best.text.lowercased(),
           existingBest.cost + 1.5 < best.totalCost {
            return
        }

        let attestedPair = model.bigramCost(best.left, best.right) != nil
        let u1 = model.unigramCost(best.left)
        let u2 = model.unigramCost(best.right)
        let frequencyOK = attestedPair || (u1 <= 11.5 && u2 <= 11.5 && min(u1, u2) <= 10.5)
        let leadOK = candidates.count == 1 || (candidates[1].totalCost - best.totalCost) >= 1.5

        // Note: `lmCost` includes 0.92 stupid-backoff per unattested word (+1.84 for two words),
        // so `lmSum <= 22.0` corresponds to `u1 + u2 <= ~20.1` for unattested everyday word pairs.
        if best.lmSum <= 22.0 && frequencyOK && leadOK {
            replacement = best.text
            readings.removeAll { $0.text.lowercased() == best.text.lowercased() }
            readings.insert(reading, at: 0)
        } else if !readings.contains(where: { $0.text.lowercased() == best.text.lowercased() }) {
            // Strip-only offer when the pair is plausible (lmSum <= 24.5) but not clear enough for auto-split.
            readings.insert(reading, at: 0)
        }
    }

    /// Bounded diagonal-neighbor retry when standard beam=48, maxTapCost=9.0 search finds zero
    /// readings on an unknown 4–12 letter English word.
    ///
    /// On iPhone QWERTY, row-staggered diagonals like `p↔l`, `o↔k`, `i↔j`, and `e↔s` sit at
    /// ~8.88 nats dead-center, so any tap slightly upper-right on `p` crosses 9.0 nats and gets
    /// pruned (`bepow` → `below`). Restricting the retry strictly to physical neighbors
    /// (`<= 1.28` key-pitch Euclidean distance) and same-length substitutions (`maxEdits: 0`)
    /// preserves original Gaussian scoring and avoids polluting distant-letter words.
    func applyAfterwordDiagonalRetry(
        typed: String,
        costs: [[Double]],
        letters: [UInt8],
        keys: Keys,
        prev: Int?,
        literalIndex: Int?,
        literalCost: Double,
        frame: NeuralFrame?,
        replacement: inout String?,
        readings: inout [Reading]
    ) {
        let pitchW = Double(keys.pitch.width)
        let pitchH = Double(keys.pitch.height)
        guard pitchW > 0, pitchH > 0 else { return }

        var codeCentre = [CGPoint?](repeating: nil, count: model.characters.count)
        for (ch, pt) in keys.centres {
            if let code = model.codes[ch] { codeCentre[Int(code)] = pt }
        }

        let maxNeighborPitch = 1.28
        let allowedPerTap: [Set<Int>] = letters.map { typedCode in
            let code = Int(typedCode)
            var allowed: Set<Int> = [code]
            guard let origin = codeCentre[code] else { return allowed }
            for other in 1..<codeCentre.count {
                guard let pt = codeCentre[other] else { continue }
                let dx = (Double(pt.x) - Double(origin.x)) / pitchW
                let dy = (Double(pt.y) - Double(origin.y)) / pitchH
                if dx * dx + dy * dy <= maxNeighborPitch * maxNeighborPitch {
                    allowed.insert(other)
                }
            }
            return allowed
        }

        let hits = search(
            model,
            costs,
            range: 0..<costs.count,
            limit: parameters.candidates,
            maxEdits: 0,
            skipping: neverSuggest.words,
            beam: 96,
            maxTapCostOverride: 10.5,
            allowedCodesPerTap: allowedPerTap
        )

        var candidates: [Reading] = []
        for (word, spatial) in hits where word != literalIndex && !neverSuggest.follows(word, after: prev) {
            let text = model.word(word)
            guard text.lowercased() != typed else { continue }
            let lm = neuralLM(lmCost(word, after: prev), word: text, frame: frame)
            let cost = spatial + parameters.lmWeight * lm + properNounCost(for: text)
            if cost < literalCost {
                candidates.append(Reading(text: text, cost: cost))
            }
        }
        guard !candidates.isEmpty else { return }
        candidates.sort { $0.cost < $1.cost }

        var seen = Set<String>()
        let unique = candidates.filter { seen.insert($0.text.lowercased()).inserted }
        guard let best = unique.first else { return }
        readings = Array(unique.prefix(3))

        let margin = max(parameters.autoMargin, 4.0)
        let leadOK = unique.count == 1 || (unique[1].cost - best.cost) >= 2.0
        if literalCost - best.cost >= margin,
           leadOK,
           neuralAllows(best.text, accentOnly: false, frame: frame) {
            replacement = best.text
        }
    }
}

#if !AFTERWORD_DISTRIBUTION
extension TypingDecoder {
    /// How many candidates the phone's typing log keeps for each word.
    static let loggedCandidates = 20

    /// CBT-177: the word's readings past the three `Decision.readings` and two `nearMisses` it
    /// hands on, best first by the decoder's own cost and never cut off at what the typed word
    /// costs: `scored`, every word its search `found` (by index, with its spatial cost), and with
    /// `candidateBeam` every word a search that wide finds.
    func afterwordCandidates(
        found: [Int: Double], scored: [Reading], typed: String, costs: [[Double]], letters: [UInt8],
        prev: Int?, literalIndex: Int?, frame: NeuralFrame?
    ) -> [Reading] {
        var pool = scored
        var words = found.map { ($0.key, $0.value) }
        if candidateBeam > 0 {
            words += search(
                model, costs, range: 0..<costs.count, limit: .max, maxEdits: parameters.maxEdits,
                skipping: neverSuggest.words, beam: candidateBeam
            )
            if !userWords.isEmpty {
                for (word, spatial) in search(
                    userWords, costs, range: 0..<costs.count, limit: .max, maxEdits: parameters.maxEdits, beam: candidateBeam
                ) where userWords.codes[word] != letters {
                    pool.append(Reading(text: userWords.texts[word], cost: spatial + parameters.lmWeight * parameters.userWordCost))
                }
            }
        }
        for (word, spatial) in words where word != literalIndex && !neverSuggest.follows(word, after: prev) {
            let text = model.word(word)
            let lm = neuralLM(lmCost(word, after: prev), word: text, frame: frame)
            pool.append(Reading(text: text, cost: spatial + parameters.lmWeight * lm + properNounCost(for: text)))
        }
        var seen: Set<String> = [typed]
        return Array(pool.sorted { $0.cost < $1.cost }.filter { seen.insert($0.text.lowercased()).inserted }.prefix(candidateDepth))
    }
}
#endif
