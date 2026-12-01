import Foundation

public enum SourceDevice: String, Codable, Sendable, CaseIterable, Hashable {
    case appleWatch
    case iPhone
    case mac

    public var displayName: String {
        switch self {
        case .appleWatch:
            return "Apple Watch"
        case .iPhone:
            return "iPhone"
        case .mac:
            return "Mac"
        }
    }
}
