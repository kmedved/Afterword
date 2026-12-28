// SPDX-License-Identifier: GPL-3.0-or-later

import Testing
@testable import VaultCore

struct ImportedMarkdownTests {
    @Test func afterwordMarkdownLiftsH1IntoTitle() {
        let input = """
        # Acme Earnings Call

        - **Recorded:** Dec 9, 2026 · Apple Watch
        - **Engine:** Parakeet · `en_US`

        ---

        - **`00:00`** **Speaker 1:** Margins held up well.
        """

        let parsed = ImportedMarkdown.parse(text: input, fallbackTitle: "Acme_Earnings_Call")
        #expect(parsed.title == "Acme Earnings Call")
        #expect(parsed.body.hasPrefix("- **Recorded:** Dec 9, 2026"))
        #expect(parsed.body.contains("Margins held up well."))
        #expect(parsed.noteText.hasPrefix("Acme Earnings Call\n- **Recorded:**"))
    }

    @Test func plainTextUsesFilenameFallback() {
        let input = "Call CFO tomorrow\nAsk about divestiture timing"
        let parsed = ImportedMarkdown.parse(text: input, fallbackTitle: "Deal Notes")
        #expect(parsed.title == "Deal Notes")
        #expect(parsed.body == "Call CFO tomorrow\nAsk about divestiture timing")
    }

    @Test func levelTwoHeadingStaysInBody() {
        let input = "## Section One\nBody line"
        let parsed = ImportedMarkdown.parse(text: input, fallbackTitle: "Transcript")
        #expect(parsed.title == "Transcript")
        #expect(parsed.body == "## Section One\nBody line")
    }

    @Test func normalizesBOMCRLFAndATXClosingHashes() {
        let input = "\u{FEFF}\r\n# Q4 Review ### \r\n\r\nLine 1\r\nLine 2\r\n\r\n"
        let parsed = ImportedMarkdown.parse(text: input, fallbackTitle: "fallback")
        #expect(parsed.title == "Q4 Review")
        #expect(parsed.body == "Line 1\nLine 2")
    }

    @Test func emptyHeadingFallsBackToFilename() {
        let input = "#   \n\nBody text"
        let parsed = ImportedMarkdown.parse(text: input, fallbackTitle: "Voice Memo")
        #expect(parsed.title == "Voice Memo")
        #expect(parsed.body == "Body text")
    }

    @Test func appendableTextKeepsHeading() {
        let input = "\r\n\r\n# Follow-up Call\r\n\r\n- Point A\r\n"
        #expect(ImportedMarkdown.appendableText(from: input) == "# Follow-up Call\n\n- Point A")
    }
}
