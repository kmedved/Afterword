// SPDX-License-Identifier: GPL-3.0-or-later

import Clibsodium
import Foundation

/// A fixed-size buffer for key material.
///
/// The bytes live in memory this type owns and are wiped with `sodium_memzero`
/// when the value is deallocated. Contents never change after initialization,
/// which is why sharing an instance across threads is safe.
///
/// This narrows, but cannot close, the window in which keys sit in RAM: copies
/// made by callers (for example `Data` read from the Keychain) are outside its
/// control. See docs/THREAT_MODEL.md.
public final class SecretBytes: @unchecked Sendable, ContiguousBytes {
    private let pointer: UnsafeMutableRawPointer
    public let count: Int

    /// Allocates `count` bytes and lets `initializer` fill them in.
    init(count: Int, initializer: (UnsafeMutableRawBufferPointer) throws -> Void) rethrows {
        Sodium.ensureReady()
        precondition(count >= 0)
        self.count = count
        self.pointer = UnsafeMutableRawPointer.allocate(byteCount: max(count, 1), alignment: 16)
        do {
            try initializer(UnsafeMutableRawBufferPointer(start: pointer, count: count))
        } catch {
            sodium_memzero(pointer, max(count, 1))
            pointer.deallocate()
            throw error
        }
    }

    /// Fresh random bytes from the operating system CSPRNG.
    public convenience init(randomCount count: Int) {
        self.init(count: count) { buffer in
            if let base = buffer.baseAddress { randombytes_buf(base, buffer.count) }
        }
    }

    /// Copies `bytes` into a new secret buffer. The caller remains responsible
    /// for wiping its own copy.
    public convenience init(copying bytes: some ContiguousBytes) {
        let length = bytes.withUnsafeBytes { $0.count }
        self.init(count: length) { destination in
            bytes.withUnsafeBytes { source in
                if let dst = destination.baseAddress, let src = source.baseAddress {
                    dst.copyMemory(from: src, byteCount: source.count)
                }
            }
        }
    }

    deinit {
        sodium_memzero(pointer, max(count, 1))
        pointer.deallocate()
    }

    public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try body(UnsafeRawBufferPointer(start: pointer, count: count))
    }

    /// Constant-time comparison.
    public func constantTimeEquals(_ other: SecretBytes) -> Bool {
        guard count == other.count else { return false }
        if count == 0 { return true }
        return other.withUnsafeBytes { sodium_memcmp(pointer, $0.baseAddress!, count) == 0 }
    }

    /// Concatenates secret buffers without passing through unmanaged memory.
    static func concatenating(_ parts: [SecretBytes]) -> SecretBytes {
        let total = parts.reduce(0) { $0 + $1.count }
        return SecretBytes(count: total) { destination in
            var offset = 0
            for part in parts {
                part.withUnsafeBytes { source in
                    if let src = source.baseAddress, source.count > 0 {
                        (destination.baseAddress! + offset).copyMemory(from: src, byteCount: source.count)
                    }
                }
                offset += part.count
            }
        }
    }

    /// Hex encoding. Only for tests, fixtures and the recovery tool.
    var hexString: String {
        withUnsafeBytes { Data($0) }.hexString
    }
}

extension Data {
    /// Lowercase hexadecimal encoding.
    public var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }

    /// Parses lowercase or uppercase hexadecimal. Returns nil on malformed input.
    public init?(hexString: String) {
        let characters = Array(hexString.utf8)
        guard characters.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(characters.count / 2)
        var index = 0
        while index < characters.count {
            guard let high = Self.hexValue(characters[index]),
                  let low = Self.hexValue(characters[index + 1]) else { return nil }
            bytes.append(high << 4 | low)
            index += 2
        }
        self.init(bytes)
    }

    private static func hexValue(_ character: UInt8) -> UInt8? {
        switch character {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): character - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): character - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): character - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    /// Overwrites the contents with zeros. Best effort: copies made earlier by
    /// Foundation are not affected.
    public mutating func wipe() {
        let length = count
        withUnsafeMutableBytes { buffer in
            if let base = buffer.baseAddress { sodium_memzero(base, length) }
        }
    }
}
