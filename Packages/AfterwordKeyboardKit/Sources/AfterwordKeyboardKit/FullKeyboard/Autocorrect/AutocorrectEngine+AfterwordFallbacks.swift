import Foundation
import UIKit

/// Afterword's guarded `UITextChecker` fallback for unknown 4–12 letter English words when
/// `TypingDecoder` produces zero readings AND zero near-misses (e.g., `pelow` → `below`,
/// `grammer` → `grammar`).
///
/// Strictly same-length single substitutions/transpositions only so prefix/suffix technical
/// tokens (`cmake`, `mmap`, `workerd`, `bruh`, `ptal`, `redis`, `oauth`) are never falsely
/// edited by a deletion or insertion.
@MainActor
extension AutocorrectEngine {
    func afterwordShortWordSpellFallback(for token: String) -> String? {
        let lower = token.lowercased()
        guard language == .english,
              token.count >= 4, token.count <= 12,
              !token.contains("'"),
              let model = decoder?.model,
              model.language == "en",
              model.index(of: lower) == nil,
              !knowsAsTyped(token),
              properNoun(for: token) == nil,
              !Self.shorthandAllowlist.contains(lower),
              !TypingDecoder.afterwordCompoundAllowlist.contains(lower) else { return nil }

        // Standalone prose token only (after whitespace or opening mark).
        let before = beforeInput ?? ""
        guard before.hasSuffix(token),
              before.dropLast(token.count).last.map({ $0.isWhitespace || "([{\"'".contains($0) }) ?? true else {
            return nil
        }
        // Leave mid-sentence manual capitals (names/brands like "Declan", "Chiara") alone.
        if token.first?.isUppercase == true, !Self.startsSentence(before: before, token: token) {
            return nil
        }

        let guesses = checker.guesses(for: token)
        spellingGuesses = (token, guesses)
        guard !guesses.isEmpty else { return nil }

        let previous = Self.previousWord(before, token: token)
        struct RankedGuess {
            let rank: Int
            let raw: String
            let unigram: Double
            let editCost: Double
        }

        var ranked: [RankedGuess] = []
        for (rank, guess) in guesses.prefix(3).enumerated() {
            guard let raw = usableGuess(guess, typed: token, among: guesses),
                  !raw.contains(" ") else { continue }
            let candidate = raw.lowercased()
            // Strictly same-length single substitution or adjacent transposition.
            guard candidate.count == lower.count,
                  let index = model.index(of: candidate),
                  let editCost = Self.singleEditKeyboardCost(
                      from: lower, to: candidate, language: layoutLanguage, letters: layoutLetters
                  ),
                  editCost > 0,
                  mayOffer(raw, after: previous) else { continue }
            let unigram = model.unigramCost(index)
            guard unigram <= 12.5 else { continue }
            ranked.append(RankedGuess(rank: rank, raw: raw, unigram: unigram, editCost: editCost))
        }
        guard !ranked.isEmpty else { return nil }

        // 1. Adjacent-key substitution or transposition (`editCost <= 0.70`).
        let adjacent = ranked.filter { $0.editCost <= 0.70 }.sorted { $0.unigram < $1.unigram }
        if let best = adjacent.first {
            let competing = ranked.filter { $0.raw.lowercased() != best.raw.lowercased() }
            let clearLead = competing.allSatisfy { $0.unigram - best.unigram >= 1.5 }
            if clearLead {
                return cased(best.raw, typed: token)
            }
        }

        // 2. Non-adjacent same-length edit (`pelow` -> `below`, `grammer` -> `grammar`):
        // require UIKit's #1 guess, common English word (`unigram <= 10.0`), and no competing
        // same-length edit-1 word within 2.0 nats.
        guard let top = ranked.first, top.rank == 0, top.unigram <= 10.0 else { return nil }
        let competing = ranked.dropFirst().filter { $0.unigram - top.unigram < 2.0 }
        guard competing.isEmpty else { return nil }
        return cased(top.raw, typed: token)
    }
}
