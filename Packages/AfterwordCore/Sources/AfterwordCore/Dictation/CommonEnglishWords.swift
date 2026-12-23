import Darwin
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Whether a lowercase word is an ordinary English word, for `DictationFormatter.format`'s
/// `isCommonWord` (sound-alike spelling never respells one as a name or a technical term). The
/// Afterword keyboard's check (`KeyboardCommonWordChecker`), shared so another app formats the same
/// way: a word the books mostly write capitalized (`en.names`, share ≥ 90) is a name, not a common
/// word; a word in `en.valid` is one; otherwise the system spell checker decides (iOS).
///
/// The keyboard reads the two lists from its own bundle; another app reads the copies Afterword
/// leaves in the shared-speech App Group (`SharedSpeechExport.commonEnglishWords(in:)`).
public final class CommonEnglishWords: @unchecked Sendable {
    public static let namesFileName = "en.names"
    public static let validFileName = "en.valid"

    private let names: SortedWordList?
    private let valid: SortedWordList?
    private let cache = NSLock()
    private var cached: [String: Bool] = [:]
    private static let maxCachedWords = 4_096

    /// Lists that can't be read are skipped (the spell checker then decides more often).
    public init(names: URL?, valid: URL?) {
        self.names = names.flatMap(SortedWordList.init(url:))
        self.valid = valid.flatMap(SortedWordList.init(url:))
    }

    public func isCommonEnglishWord(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        guard lower.count >= 2, lower.utf8.count <= 64,
              lower.unicodeScalars.allSatisfy({ $0.isASCII && ($0.value >= 97 && $0.value <= 122) }) else {
            return false
        }
        cache.lock()
        let hit = cached[lower]
        cache.unlock()
        if let hit { return hit }
        let result = compute(lower)
        cache.lock()
        if cached.count >= Self.maxCachedWords { cached.removeAll(keepingCapacity: true) }
        cached[lower] = result
        cache.unlock()
        return result
    }

    private func compute(_ lower: String) -> Bool {
        // High capitalization share in Google Books Ngram data means it's predominantly a proper name.
        if let nameShare = names?.value(of: lower), nameShare >= 90 {
            return false
        }
        if valid?.contains(lower) == true {
            return true
        }
        #if canImport(UIKit) && !os(watchOS)
        let checker = UITextChecker()
        let range = NSRange(location: 0, length: lower.utf16.count)
        return checker.rangeOfMisspelledWord(
            in: lower,
            range: range,
            startingAt: 0,
            wrap: false,
            language: "en_US"
        ).location == NSNotFound
        #else
        return false
        #endif
    }
}

/// A sorted word list: one lowercase NFC spelling per line, alone or followed by a tab and a number
/// (a cost, a percent) or a spelling, sorted by its UTF-8 bytes, newline-terminated. The file is
/// memory-mapped read-only and searched in place by bisection: no copy and no set, so a 5 MB list
/// costs only the clean pages its lookups touch, which iOS can drop under pressure.
/// The keyboard's lists are its `BundledWordList`s. Adapted from MIT-licensed anomalyco/hex
/// `HexWordList` (see THIRD_PARTY_NOTICES.md).
public final class SortedWordList: @unchecked Sendable {
    private let byteCount: Int
    private let base: UnsafePointer<UInt8>

    public init?(url: URL) {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0 else { return nil }
        let size = Int(info.st_size)
        guard let mapped = mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0), mapped != MAP_FAILED else { return nil }
        let bytes = UnsafePointer(mapped.assumingMemoryBound(to: UInt8.self))
        guard bytes[size - 1] == 10 else { munmap(mapped, size); return nil }
        base = bytes
        byteCount = size
    }

    deinit {
        munmap(UnsafeMutableRawPointer(mutating: base), byteCount)
    }

    /// Whether the list has `word` (lowercase NFC): one bisection over the mapped bytes, nothing
    /// allocated for a native string.
    public func contains(_ word: String) -> Bool {
        line(of: word) != nil
    }

    /// The number after `word`'s tab, or nil when the list lacks the word or its line has none.
    public func value(of word: String) -> Int? {
        guard let (end, next) = line(of: word), end < next else { return nil }
        var value = 0
        for i in (end + 1)..<next {
            let digit = Int(base[i]) - 48
            guard (0...9).contains(digit) else { return nil }
            value = value * 10 + digit
        }
        return value
    }

    /// The text after `word`'s tab, or nil when the list lacks the word or its line has none.
    public func text(of word: String) -> String? {
        guard let (end, next) = line(of: word), end < next else { return nil }
        return String(decoding: UnsafeBufferPointer(start: base + end + 1, count: next - end - 1), as: UTF8.self)
    }

    /// Where `word`'s line ends (its tab or newline) and where its newline is.
    private func line(of word: String) -> (end: Int, next: Int)? {
        var word = word
        return word.withUTF8 { key -> (Int, Int)? in
            guard !key.isEmpty else { return nil }
            var lo = 0, hi = byteCount
            while lo < hi {
                // The line holding the middle byte: back to its start, on to its tab or newline.
                var start = (lo + hi) / 2
                while start > lo, base[start - 1] != 10 { start -= 1 }
                var end = start
                while base[end] != 10, base[end] != 9 { end += 1 }
                var next = end
                while base[next] != 10 { next += 1 }
                var order = 0
                var k = 0
                while order == 0, k < key.count, start + k < end {
                    order = Int(base[start + k]) - Int(key[k])
                    k += 1
                }
                if order == 0 { order = (end - start) - key.count }
                if order == 0 { return (end, next) }
                if order < 0 { lo = next + 1 } else { hi = start }
            }
            return nil
        }
    }
}
