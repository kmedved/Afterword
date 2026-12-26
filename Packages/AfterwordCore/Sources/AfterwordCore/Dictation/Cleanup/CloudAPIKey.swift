import CryptoKit
import Foundation

/// One of the owner's keys for a provider. The key itself goes only into the Keychain and a request's header; everything
/// else knows it by `id`.
public struct CloudAPIKey: Equatable, Identifiable, Sendable {
    public let provider: DictationCloudProvider
    public let value: String
    /// `anthropic:3f2a91c04be7d815`: the provider and the first 16 hex digits of the key's SHA-256, the same on every
    /// device. Its backoff is kept by this.
    public let id: String

    public init(_ value: String, for provider: DictationCloudProvider) {
        self.provider = provider
        self.value = value
        let digest = SHA256.hash(data: Data(value.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        id = "\(provider.rawValue):\(digest)"
    }

    /// How Settings shows it: "••••1234".
    public var masked: String { "••••" + value.suffix(4) }
}

/// A change to a provider's keys, made in Settings.
public enum ProviderKeyEdit: Sendable {
    /// The last one asked: the first key, or a backup for the ones there.
    case add(String)
    case replace(CloudAPIKey, with: String)
    case remove(CloudAPIKey)

    /// The key it takes away.
    public var dropped: CloudAPIKey? {
        switch self {
        case .add: nil
        case .replace(let key, _), .remove(let key): key
        }
    }

    /// The keys whose backoff it ends: the one it takes away and the one entered.
    public func touched(for provider: DictationCloudProvider) -> [CloudAPIKey] {
        let entered: String? = switch self {
        case .add(let key), .replace(_, let key): key.trimmingCharacters(in: .whitespacesAndNewlines)
        case .remove: nil
        }
        return [dropped, entered.map { CloudAPIKey($0, for: provider) }].compactMap { $0 }
    }

    /// `keys` after it, in order, each once.
    func applied(to keys: [String]) -> [String] {
        var keys = keys
        switch self {
        case .add(let key): keys.append(key)
        case .replace(let old, let key):
            // One replaced on another device meanwhile isn't there to take its place.
            if let index = keys.firstIndex(of: old.value) { keys[index] = key } else { keys.append(key) }
        case .remove(let old): keys.removeAll { $0 == old.value }
        }
        var seen = Set<String>()
        return keys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
