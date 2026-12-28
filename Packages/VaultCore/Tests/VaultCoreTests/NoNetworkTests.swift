// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing

/// v1 makes no network requests. This mirrors scripts/check-no-network.sh so
/// `swift test` enforces the rule too.
@Suite struct NoNetworkTests {
    static let forbidden = [
        "import Network", "import WebKit", "import SafariServices", "import MultipeerConnectivity",
        "import CloudKit", "URLSession", "URLRequest", "NWConnection", "NWListener", "NWBrowser",
        "WKWebView", "CFSocket", "CFStream", "getaddrinfo", "NSURLConnection",
    ]

    @Test func sourcesUseNoNetworkingAPIs() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let roots = ["VaultCore/Sources", "App", "Shared", "Controls"].map { repository.appendingPathComponent($0) }
        var violations = [String]()
        for root in roots where FileManager.default.fileExists(atPath: root.path) {
            let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }
                .filter { $0.pathExtension == "swift" } ?? []
            for file in files {
                let text = try String(contentsOf: file, encoding: .utf8)
                for token in Self.forbidden where text.contains(token) {
                    violations.append("\(file.lastPathComponent): \(token)")
                }
            }
        }
        #expect(violations.isEmpty, "Networking APIs found: \(violations)")
    }
}
