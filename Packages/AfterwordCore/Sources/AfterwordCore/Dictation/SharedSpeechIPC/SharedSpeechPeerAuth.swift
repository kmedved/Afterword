#if os(macOS)
import Darwin
import Foundation
import Security

/// Verified identity of a peer connected to the Mac shared-speech Unix-domain socket.
public struct SharedSpeechPeerIdentity: Equatable, Sendable {
    public var uid: uid_t
    public var pid: pid_t
    public var signingIdentifier: String
    public var teamIdentifier: String?

    public init(
        uid: uid_t,
        pid: pid_t,
        signingIdentifier: String,
        teamIdentifier: String?
    ) {
        self.uid = uid
        self.pid = pid
        self.signingIdentifier = signingIdentifier
        self.teamIdentifier = teamIdentifier
    }
}

public enum SharedSpeechPeerAuthError: Error, Equatable, Sendable, LocalizedError {
    case peerTokenUnavailable
    case uidMismatch(expected: uid_t, actual: uid_t)
    case codeSignatureInvalid(String)
    case teamMismatch(expected: String, actual: String?)
    case bundleIdentifierNotAllowed(String?)

    public var errorDescription: String? {
        switch self {
        case .peerTokenUnavailable:
            return "Could not read peer credentials"
        case let .uidMismatch(expected, actual):
            return "Peer UID \(actual) does not match expected UID \(expected)"
        case let .codeSignatureInvalid(reason):
            return "Peer code signature invalid (\(reason))"
        case let .teamMismatch(expected, actual):
            return "Peer team \(actual ?? "none") does not match expected team \(expected)"
        case let .bundleIdentifierNotAllowed(actual):
            return "Peer bundle identifier \(actual ?? "none") is not authorized"
        }
    }
}

/// Verifies whether a newly accepted Unix-domain socket peer is authorized to use the engine.
public protocol SharedSpeechPeerAuthorizer: Sendable {
    func authorize(fileDescriptor: Int32) -> Result<SharedSpeechPeerIdentity, SharedSpeechPeerAuthError>
}

/// Production macOS peer authorizer: enforces same-UID and verifies the connecting process's live
/// code signature via kernel-provided `audit_token_t` (`LOCAL_PEERTOKEN`), Apple-anchored Team ID,
/// and allowlisted signing identifier.
public struct MacSharedSpeechPeerAuthorizer: SharedSpeechPeerAuthorizer, Sendable {
    public let expectedUID: uid_t
    public let expectedTeamIdentifier: String
    public let allowedBundleIDs: Set<String>
    public let requireAppleAnchor: Bool

    public init(
        expectedUID: uid_t = geteuid(),
        expectedTeamIdentifier: String = SharedSpeechIPCProtocol.defaultTeamIdentifier,
        allowedBundleIDs: Set<String> = SharedSpeechIPCProtocol.defaultAllowedClientBundleIDs,
        requireAppleAnchor: Bool = true
    ) {
        self.expectedUID = expectedUID
        self.expectedTeamIdentifier = expectedTeamIdentifier
        self.allowedBundleIDs = allowedBundleIDs
        self.requireAppleAnchor = requireAppleAnchor
    }

    /// Reads the kernel-verified `audit_token_t`, EUID, and PID of a connected `AF_UNIX` socket peer.
    public static func peerAuditToken(
        for fileDescriptor: Int32
    ) -> (token: audit_token_t, euid: uid_t, pid: pid_t)? {
        var token = audit_token_t()
        var tokenLength = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fileDescriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &tokenLength) == 0,
              Int(tokenLength) == MemoryLayout<audit_token_t>.size else {
            return nil
        }
        // BSD audit_token_t layout (defined in <bsm/libbsm.h>):
        // val[0]=auid, val[1]=euid, val[2]=egid, val[3]=ruid, val[4]=rgid, val[5]=pid
        let tokenEUID = uid_t(token.val.1)
        let tokenPID = pid_t(bitPattern: token.val.5)
        var peerEUID: uid_t = 0
        var peerEGID: gid_t = 0
        guard getpeereid(fileDescriptor, &peerEUID, &peerEGID) == 0,
              peerEUID == tokenEUID else {
            return nil
        }
        return (token, tokenEUID, tokenPID)
    }

    public func authorize(fileDescriptor: Int32) -> Result<SharedSpeechPeerIdentity, SharedSpeechPeerAuthError> {
        guard let peer = Self.peerAuditToken(for: fileDescriptor) else {
            return .failure(.peerTokenUnavailable)
        }
        guard peer.euid == expectedUID else {
            return .failure(.uidMismatch(expected: expectedUID, actual: peer.euid))
        }

        var tokenCopy = peer.token
        let tokenData = Data(bytes: &tokenCopy, count: MemoryLayout<audit_token_t>.size)
        let attributes: [CFString: Any] = [kSecGuestAttributeAudit: tokenData]

        var secCode: SecCode?
        let copyStatus = SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &secCode)
        guard copyStatus == errSecSuccess, let secCode else {
            return .failure(.codeSignatureInvalid("SecCodeCopyGuestWithAttributes=\(copyStatus)"))
        }

        var requirement: SecRequirement?
        if requireAppleAnchor {
            guard Self.isSafeTeamIdentifier(expectedTeamIdentifier) else {
                return .failure(.codeSignatureInvalid("invalid team configuration"))
            }
            let reqString = "anchor apple generic and certificate leaf[subject.OU] = \"\(expectedTeamIdentifier)\""
            let reqStatus = SecRequirementCreateWithString(reqString as CFString, [], &requirement)
            guard reqStatus == errSecSuccess, requirement != nil else {
                return .failure(.codeSignatureInvalid("SecRequirementCreateWithString=\(reqStatus)"))
            }
        }

        var cfError: Unmanaged<CFError>?
        let validityStatus = SecCodeCheckValidityWithErrors(secCode, [], requirement, &cfError)
        if validityStatus != errSecSuccess {
            let reason = (cfError?.takeRetainedValue() as Error?)?.localizedDescription
                ?? "OSStatus \(validityStatus)"
            return .failure(.codeSignatureInvalid(reason))
        }

        var staticCode: SecStaticCode?
        let staticStatus = SecCodeCopyStaticCode(secCode, [], &staticCode)
        guard staticStatus == errSecSuccess, let staticCode else {
            return .failure(.codeSignatureInvalid("SecCodeCopyStaticCode=\(staticStatus)"))
        }

        var infoCF: CFDictionary?
        let infoStatus = SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &infoCF
        )
        guard infoStatus == errSecSuccess, let info = infoCF as? [String: Any] else {
            return .failure(.codeSignatureInvalid("SecCodeCopySigningInformation=\(infoStatus)"))
        }

        let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String
        guard teamID == expectedTeamIdentifier else {
            return .failure(.teamMismatch(expected: expectedTeamIdentifier, actual: teamID))
        }

        let signingID = info[kSecCodeInfoIdentifier as String] as? String
        guard let signingID, allowedBundleIDs.contains(signingID) else {
            return .failure(.bundleIdentifierNotAllowed(signingID))
        }

        return .success(SharedSpeechPeerIdentity(
            uid: peer.euid,
            pid: peer.pid,
            signingIdentifier: signingID,
            teamIdentifier: teamID
        ))
    }

    private static func isSafeTeamIdentifier(_ team: String) -> Bool {
        !team.isEmpty && team.count <= 32 && team.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }
}
#endif
