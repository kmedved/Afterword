#if !AFTERWORD_DISTRIBUTION
import Foundation

/// What the hub knows about what the owner is doing right now (`GET /v1/context`): active T3 Code threads, the last few
/// minutes' dictations on every device, recurring phrases of the owner's field and the vocabulary learned from them.
public struct HubContextSnapshot: Codable, Equatable, Sendable {
    public struct Thread: Codable, Equatable, Sendable {
        public var project: String
        public var title: String

        public init(project: String, title: String) {
            self.project = project
            self.title = title
        }
    }

    public var activeT3: [Thread]
    /// The newest messages of the thread the owner last wrote in: "nba_darko — Shot Clock | User: … | Assistant: …".
    public var activeT3Snippet: String?
    public var recentDictations: [RecentDictation]
    public var domainPhrases: [String]
    /// Names and terms from the owner's own dictations, none of them in the personal dictionary.
    public var autoDomainTerms: [String]

    public init(
        activeT3: [Thread] = [], activeT3Snippet: String? = nil, recentDictations: [RecentDictation] = [],
        domainPhrases: [String] = [], autoDomainTerms: [String] = []
    ) {
        self.activeT3 = activeT3
        self.activeT3Snippet = activeT3Snippet
        self.recentDictations = recentDictations
        self.domainPhrases = domainPhrases
        self.autoDomainTerms = autoDomainTerms
    }

    /// "Active T3 threads: nba_darko — Shot Clock Research; Afterword — CBT-118".
    public var activeWorkContext: String? {
        activeT3.isEmpty ? nil : "Active T3 threads: " + activeT3.map { "\($0.project) — \($0.title)" }.joined(separator: "; ")
    }

    /// Without the terms the owner ignores on this device (`AutoDomainTermBlocklist`).
    public func ignoring(_ terms: [String]) -> HubContextSnapshot {
        let ignored = Set(terms.map { $0.lowercased() })
        var kept = self
        kept.domainPhrases.removeAll { ignored.contains($0.lowercased()) }
        kept.autoDomainTerms.removeAll { ignored.contains($0.lowercased()) }
        return kept
    }
}

extension HubContextSnapshot {
    /// An older hub leaves out what it doesn't know.
    public init(from decoder: Decoder) throws {
        self.init()
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        saved.read(.activeT3, into: &activeT3)
        saved.read(.activeT3Snippet, into: &activeT3Snippet)
        saved.read(.recentDictations, into: &recentDictations)
        saved.read(.domainPhrases, into: &domainPhrases)
        saved.read(.autoDomainTerms, into: &autoDomainTerms)
    }
}

/// What the hub has of a dictation streamed to it: the stream's id and, when the hub's answer was used, the text it kept
/// for the owner's other devices as it gave that answer.
public struct HubHeardDictation: Codable, Equatable, Sendable {
    public var id: String
    public var text: String?

    public init(id: String, text: String? = nil) {
        self.id = id
        self.text = text
    }

    /// The hub's answer won: `raw`, unless the hub cleaned it up.
    public init(id: String, raw: String, cleanup: HubPipelinedCleanup?) {
        self.init(id: id, text: cleanup?.cleanedText ?? raw)
    }
}

/// The hub's context, kept in memory. It is fetched in the background as a dictation starts, so cleanup reads whatever
/// arrived by Stop and never waits for it.
public final class HubContextClient: @unchecked Sendable {
    public static let shared = HubContextClient()
    /// A dictation started this soon after the last fetch doesn't fetch again.
    static let refreshInterval: TimeInterval = 10
    /// A snapshot older than this says nothing about what the owner is doing now.
    static let maxAge: TimeInterval = 30 * 60

    private let session: URLSession
    private let lock = NSLock()
    private var cached: (snapshot: HubContextSnapshot, at: Date)?
    private var lastRefresh: Date?

    public init(configuration: URLSessionConfiguration = HubTranscriptionClient.defaultConfiguration()) {
        session = URLSession(configuration: configuration)
    }

    /// The last snapshot that arrived. Never touches the network.
    public func snapshot(now: Date = Date()) -> HubContextSnapshot? {
        lock.withLock { cached.flatMap { now.timeIntervalSince($0.at) < Self.maxAge ? $0.snapshot : nil } }
    }

    /// Fetches the context in the background.
    @discardableResult
    public func refresh(endpoint: TrainingHubEndpoint?, now: Date = Date()) -> Task<Void, Never>? {
        guard let endpoint, let request = Self.request("GET", endpoint) else { return nil }
        let isDue = lock.withLock {
            if let lastRefresh, now.timeIntervalSince(lastRefresh) < Self.refreshInterval { return false }
            lastRefresh = now
            return true
        }
        guard isDue else { return nil }
        return Task { [self] in
            guard let (data, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let snapshot = try? JSONDecoder().decode(HubContextSnapshot.self, from: data) else { return }
            lock.withLock { cached = (snapshot, Date()) }
        }
    }

    /// Fetches the context for a screen that shows it: the last one when the hub can't be reached.
    public func fetch(endpoint: TrainingHubEndpoint?) async -> HubContextSnapshot? {
        guard let endpoint, let request = Self.request("GET", endpoint),
              let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let fetched = try? JSONDecoder().decode(HubContextSnapshot.self, from: data) else { return snapshot() }
        lock.withLock { cached = (fetched, Date()) }
        return fetched
    }

    /// Tells the hub what was just dictated, for the owner's other devices. Nothing waits for it, and a hub that can't be
    /// reached only misses this one. Callers pass nothing from a secure field or a password manager.
    ///
    /// `heard`: this dictation as the hub has it. The same text isn't sent again; any other replaces what the hub kept
    /// under that id.
    public func post(_ text: String, heard: HubHeardDictation? = nil, endpoint: TrainingHubEndpoint?) {
        let words = text.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty, words != heard?.text?.split(whereSeparator: \.isWhitespace),
              let endpoint, var request = Self.request("POST", endpoint) else { return }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode([
            "text": String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(RecentDictationContextStore.maxCharacters)),
            // One of its own when nothing was streamed, so it never takes another dictation's place.
            "dictationId": heard?.id ?? UUID().uuidString,
        ])
        session.dataTask(with: request).resume()
    }

    private static func request(_ method: String, _ endpoint: TrainingHubEndpoint) -> URLRequest? {
        guard endpoint.isUsable, let base = URL(string: endpoint.url) else { return nil }
        var request = URLRequest(url: base.appendingPathComponent("v1").appendingPathComponent("context"), timeoutInterval: 3)
        request.httpMethod = method
        request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        return request
    }
}
#endif
