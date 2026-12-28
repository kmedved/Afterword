// SPDX-License-Identifier: GPL-3.0-or-later
// From DARKO Notes (DEC-113).

import SwiftUI

/// Multi-line entry for the 24 recovery words. Autocorrect and suggestions are off.
struct RecoveryPhraseField: View {
    @Binding var text: String

    var body: some View {
        TextField("24 words, separated by spaces", text: $text, axis: .vertical)
            .lineLimit(4 ... 8)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .keyboardType(.asciiCapable)
            .font(.body.monospaced())
    }
}

/// The 24 words in a numbered grid.
struct RecoveryWordsGrid: View {
    let words: [String]

    /// Two columns, numbered down each column (1-12, then 13-24), with a gap
    /// every four rows so it's easy to keep your place while copying. Words
    /// never wrap or hyphenate, so nobody copies down "daugh-ter".
    var body: some View {
        let rows = (words.count + 1) / 2
        Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 10) {
            ForEach(0 ..< rows, id: \.self) { row in
                if row > 0 && row % 4 == 0 {
                    Color.clear.frame(height: 6).gridCellUnsizedAxes(.horizontal)
                }
                GridRow {
                    ForEach([row, row + rows], id: \.self) { index in
                        if index < words.count {
                            HStack(spacing: 8) {
                                Text("\(index + 1)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 20, alignment: .trailing)
                                Text(words[index])
                                    .font(.body.monospaced())
                                    .lineLimit(1)
                                    .fixedSize()
                                    .accessibilityIdentifier("recovery-word-\(index + 1)")
                            }
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }
}

/// Shows the Emergency Kit for a freshly created or rotated Recovery Key.

struct ProgressOverlay: View {
    let message: String

    var body: some View {
        ZStack {
            Color.black.opacity(0.2).ignoresSafeArea()
            VStack(spacing: 12) {
                ProgressView()
                Text(message)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .padding(40)
        }
    }
}
