import Foundation

/// A new empty folder, deleted with this object. A suite keeps it in a property: each test runs in a suite of its own.
final class TemporaryFolder: Sendable {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("AfterwordCoreTests-\(UUID().uuidString)", isDirectory: true)

    init() { try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }

    deinit { try? FileManager.default.removeItem(at: url) }
}
