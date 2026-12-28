// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public enum VaultError: Error, Equatable, Sendable, CustomStringConvertible {
    /// A key was wrong or data was altered. Deliberately does not say which.
    case authenticationFailed
    case corrupted(String)
    case unsupportedFormat(String)
    case weakKDFParameters(String)
    case kdfFailed
    case storage(String)
    case notFound(String)
    case invalidArgument(String)
    case recoveryPhrase(RecoveryPhraseError)
    /// A backup or archive belongs to a different vault than the one writing to it.
    case vaultMismatch
    /// The Recovery Key is valid but was not made for this backup.
    case recoveryKeyMismatch
    case io(String)

    public var description: String {
        switch self {
        case .authenticationFailed: "The key is wrong or the data was altered."
        case .corrupted(let detail): "The data is damaged (\(detail))."
        case .unsupportedFormat(let detail): "This data uses a format this version can't read (\(detail))."
        case .weakKDFParameters(let detail): "Passphrase hashing settings are below the minimum (\(detail))."
        case .kdfFailed: "Passphrase hashing failed, probably for lack of memory."
        case .storage(let detail): "Database error: \(detail)"
        case .notFound(let detail): "Not found: \(detail)"
        case .invalidArgument(let detail): "Invalid argument: \(detail)"
        case .recoveryPhrase(let error): error.description
        case .vaultMismatch: "This backup belongs to a different vault."
        case .recoveryKeyMismatch: "This Recovery Key doesn't match this backup."
        case .io(let detail): "File error: \(detail)"
        }
    }
}
