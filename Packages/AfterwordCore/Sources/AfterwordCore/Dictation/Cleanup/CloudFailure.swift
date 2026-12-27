import Foundation

/// Why a cloud model didn't clean up, rewrite, translate or summarize something, in plain words: which provider, and what
/// was wrong. Every notice, warning and diagnostics line gets its words here, so a paused key still says why it was refused.
public struct CloudFailure: Codable, Equatable, Sendable {
    /// `CloudTextError.label`'s, or a cleanup's "deadline".
    public let label: String
    public let provider: DictationCloudProvider?
    /// Every key that could be asked, in order, once its provider has refused each of them: just now or in the last 7 days.
    public let refusals: [CloudCleanupFailure]
    /// What to do about a key out of credit that cleanup passes over. Each device keeps its own record of those, so Retry
    /// Now has to be tapped where the key was refused.
    public var creditFix = "Add credit and Retry Now"

    /// Nil when `label` isn't a cloud model's failure (a reply the guard turned down, an on-device model's trouble).
    public init?(label: String?, provider: DictationCloudProvider? = nil, refusals: [CloudCleanupFailure] = []) {
        let label = label ?? ""
        let named = ["missing_key_", "backed_off_"].first(where: label.hasPrefix)
            .flatMap { DictationCloudProvider(rawValue: String(label.dropFirst($0.count))) }
        let provider = provider ?? refusals.first?.provider ?? named
        let status = Self.status(of: label)
        guard !refusals.isEmpty || status != nil || Self.isCloudLabel(label) else { return nil }
        self.label = label
        self.provider = provider
        if refusals.isEmpty, let provider, let status, CloudCleanupFailure.isAuthOrBillingStatus(status) {
            self.refusals = [CloudCleanupFailure(provider: provider, statusCode: status)]
        } else {
            self.refusals = refusals
        }
    }

    /// What a request to `provider` threw. `refusals`: its keys', all of them refused by now.
    public init?(_ error: any Error, provider: DictationCloudProvider?, refusals: [CloudCleanupFailure] = []) {
        self.init(
            label: CloudTextError.label(for: error), provider: provider,
            refusals: CloudCleanupFailure.isRefusal(error) ? refusals : []
        )
    }

    /// The provider takes none of the keys, so nothing changes until the owner does something.
    public var isAccountProblem: Bool { !refusals.isEmpty || label.hasPrefix("backed_off") }

    // MARK: Words

    /// "Anthropic key is out of credit", "Google rejected both API keys", "Both Anthropic keys failed: 1 out of credit,
    /// 1 rejected", "Google was too slow".
    public var message: String {
        breakdown.map { "\(headline): \($0)" } ?? headline
    }

    /// `message` where there's room for little: "Anthropic keys: 1 out of credit, 1 rejected".
    public var shortMessage: String {
        guard let breakdown else { return headline }
        return refusedProviders.count == 1 ? "\(company) keys: \(breakdown)" : breakdown
    }

    /// `message` with the HTTP status, for diagnostics.
    public var diagnostic: String {
        let codes = refusals.isEmpty ? [Self.status(of: label)].compactMap(\.self) : refusals.map(\.statusCode).uniqued()
        return codes.isEmpty ? message : "\(message) (HTTP \(codes.map(String.init).joined(separator: ", ")))"
    }

    /// The first part of `message`: all of it unless the keys were refused for different reasons.
    public var headline: String {
        guard isAccountProblem else { return passing }
        let providers = refusedProviders, count = refusals.count
        guard breakdown == nil else { return providers.count > 1 ? "All cloud keys failed" : "\(keys(count)) failed" }
        switch (providers.count, refusals.first?.statusCode) {
        case (2, _): return "\(providers.map(\.companyName).joined(separator: " and ")) keys \(plural)"
        case (3..., _): return shortHeadline
        case (_, 402?): return count > 1 ? "\(keys(count)) \(plural)" : "\(company) key is out of credit"
        case (_, 403?): return count > 1 ? "\(keys(count)) \(plural)" : "\(company) key has no access"
        case (_, let status):
            let object = count > 2 ? "all \(count) API keys" : count == 2 ? "both API keys" : "the API key"
            return "\(company) \(status == 401 ? "rejected" : "refused") \(object)"
        }
    }

    /// `headline` where one line has to say what happened as well: "Anthropic keys are out of credit".
    public var shortHeadline: String {
        guard refusals.count > 1, breakdown == nil else { return headline }
        return "\(refusedProviders.count > 1 ? "All cloud" : company) keys \(plural)"
    }

    /// Each key's reason, when they differ: "1 out of credit, 1 rejected", or by provider "Google out of credit, OpenAI rejected".
    public var breakdown: String? {
        guard Set(refusals.map(\.statusCode)).count > 1 else { return nil }
        let providers = refusedProviders
        if providers.count > 1 {
            return providers.map { provider in
                let reasons = refusals.filter { $0.provider == provider }.map(\.detail).uniqued()
                return "\(provider.companyName) \(reasons.joined(separator: " and "))"
            }.joined(separator: ", ")
        }
        return refusals.map(\.detail).uniqued().map { reason in
            "\(refusals.count { $0.detail == reason }) \(reason)"
        }.joined(separator: ", ")
    }

    /// `breakdown` without whose key it was: "Out of credit, rejected or no access".
    public var reasons: String {
        let words = refusals.map(\.detail).uniqued()
        let list = [words.dropLast().joined(separator: ", "), words.last ?? ""].filter { !$0.isEmpty }.joined(separator: " or ")
        return list.prefix(1).uppercased() + list.dropFirst()
    }

    /// What to do about it, where there is something: "Add credit or a backup key", "Try again in a minute".
    public var fix: String? {
        if isAccountProblem {
            if refusals.contains(where: { $0.statusCode == 402 }) {
                return breakdown == nil ? "Add credit or a backup key" : "Add credit or a working key"
            }
            return refusals.count > 1 ? "Replace the keys" : "Replace the key"
        }
        if label.hasPrefix("missing_key") { return "Add one" }
        return switch Self.status(of: label) {
        case 429?: "Try again in a minute"
        case .some(500...): "Try again later"
        default: nil
        }
    }

    /// What to do about keys cleanup is passing over: it asks a key again after credit was added only once told to.
    public var cleanupFix: String? {
        guard isAccountProblem else { return fix }
        return refusals.contains { $0.statusCode == 402 } ? creditFix : fix
    }

    /// Settings' warning while the selected provider takes none of its keys: why, what cleans up meanwhile (`fallback`),
    /// and what to do.
    public func settingsWarning(fallback: String, isAutomatic: Bool) -> String {
        let retry = refusals.map(\.backoffUntil).min().map { " and tries again on \(Self.dayFormatter.string(from: $0))" } ?? ""
        let steps = keySteps(place: "", credit: "add credit and choose Retry Now") + (isAutomatic ? [] : ["switch to Automatic"])
        return "\(message). Dictation uses \(fallback)\(retry). \(Self.sentence(steps))"
    }

    /// `message` and what to do about it, for a summary, an answer or a title: "Anthropic key is out of credit. Add credit,
    /// add a backup key in Settings → Keyboard, or choose another model."
    public func summaryMessage(keyPlace: String) -> String {
        let steps: [String] = if isAccountProblem {
            keySteps(place: " in \(keyPlace)", credit: "add credit")
        } else if label.hasPrefix("missing_key") {
            ["add one in \(keyPlace)"]
        } else {
            [fix].compactMap { $0.map { $0.prefix(1).lowercased() + $0.dropFirst() } }
        }
        return "\(message). \(Self.sentence(steps + ["choose another model"]))"
    }

    private func keySteps(place: String, credit: String) -> [String] {
        let spent = refusals.contains { $0.statusCode == 402 }
        let replaces = refusals.isEmpty || refusals.contains { $0.statusCode != 402 }
        return (spent ? [credit] : [])
            + (replaces ? [(refusals.count > 1 ? "replace the keys" : "replace the key") + place] : ["add a backup key" + place])
    }

    private static func sentence(_ steps: [String]) -> String {
        let list = steps.formatted(.list(type: .or).locale(Locale(identifier: "en_US")))
        return list.prefix(1).uppercased() + list.dropFirst() + "."
    }

    // MARK: Parts

    private var company: String { provider?.companyName ?? "The cloud provider" }

    private var refusedProviders: [DictationCloudProvider] { refusals.map(\.provider).uniqued() }

    private func keys(_ count: Int) -> String { count == 2 ? "Both \(company) keys" : "All \(count) \(company) keys" }

    /// What's wrong with several keys refused for one reason.
    private var plural: String {
        switch refusals.first?.statusCode {
        case 401?: "were rejected"
        case 402?: "are out of credit"
        case 403?: "have no access"
        default: "were refused"
        }
    }

    /// Trouble with one request, which the next may not have.
    private var passing: String {
        if label.hasPrefix("missing_key") { return provider == nil ? "No cloud API key saved" : "No \(company) API key saved" }
        if label.hasPrefix("refused_") { return "\(company) declined this text" }
        if label.hasPrefix("network_") { return "Couldn't reach \(company)" }
        switch Self.status(of: label) {
        case nil: break
        case 401?: return "\(company) rejected the API key"
        case 402?: return "\(company) key is out of credit"
        case 403?: return "\(company) key has no access"
        case 404?: return "\(company) doesn't offer this model"
        case 408?, 504?: return "\(company) was too slow"
        case 429?: return "\(company) is rate limiting this key"
        case .some(500...): return "\(company) is having problems"
        default: return "\(company) refused this request"
        }
        switch label {
        case "offline": return "No internet connection"
        case "timeout", "deadline": return "\(company) was too slow"
        case "truncated": return "\(company)'s reply was cut off"
        default: return "\(company) sent no usable reply"
        }
    }

    private static func isCloudLabel(_ label: String) -> Bool {
        ["offline", "timeout", "deadline", "truncated", "empty", "invalid_response"].contains(label)
            || ["missing_key", "backed_off", "refused_", "network_", "stop_"].contains(where: label.hasPrefix)
    }

    private static func status(of label: String) -> Int? {
        label.hasPrefix("http_") ? Int(label.dropFirst("http_".count)) : nil
    }

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()
}

private extension Array where Element: Hashable {
    /// Without repeats, in order.
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
