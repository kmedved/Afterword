// SPDX-License-Identifier: GPL-3.0-or-later
// From DARKO Notes (DEC-113).

import UIKit

/// Light Markdown styling while you type. The text stays plain Markdown; only
/// on-screen attributes change. The first non-empty line is the note's title.
///
/// Checklist markers (`- [ ]`, `- [x]`) are drawn invisible; the text view
/// puts a tappable circle over them. `[[Note title]]` links are tinted.
@MainActor
enum MarkdownHighlighter {
    /// The typeface chosen in Settings (system, serif or monospaced).
    static var design: UIFontDescriptor.SystemDesign = .default

    static var bodyFont: UIFont { font(.body) }

    /// 28pt regular title font matching the chosen note typeface, for the OneNote page canvas.
    static var titleCanvasFont: UIFont {
        var descriptor = UIFont.systemFont(ofSize: 28, weight: .regular).fontDescriptor
        if let designed = descriptor.withDesign(design) { descriptor = designed }
        return UIFont(descriptor: descriptor, size: 28)
    }

    /// The spacing of Ruled and Grid paper. Each line of text is exactly this
    /// tall on those papers, so it stays on the ruling (see `apply`).
    static var ruledLineHeight: CGFloat {
        ceil(bodyFont.lineHeight * 1.18)
    }

    private static var titleFont: UIFont { font(.title2, bold: true) }
    private static var headingFont: UIFont { font(.title3, bold: true) }
    private static var subheadingFont: UIFont { font(.headline, bold: true) }
    private static var monoFont: UIFont {
        UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 16, weight: .regular))
    }

    private static func font(_ style: UIFont.TextStyle, bold: Bool = false) -> UIFont {
        var descriptor = UIFontDescriptor.preferredFontDescriptor(withTextStyle: style)
        if let designed = descriptor.withDesign(design) { descriptor = designed }
        if bold, let bolded = descriptor.withSymbolicTraits(.traitBold) { descriptor = bolded }
        return UIFont(descriptor: descriptor, size: 0)
    }

    private static func italic(_ font: UIFont) -> UIFont {
        guard let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.traitItalic)) else { return font }
        return UIFont(descriptor: descriptor, size: 0)
    }

    private static func boldVersion(_ font: UIFont) -> UIFont {
        guard let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.traitBold)) else { return font }
        return UIFont(descriptor: descriptor, size: 0)
    }

    private static let heading = try! NSRegularExpression(pattern: "^(#{1,6})[ \\t]+.*$", options: .anchorsMatchLines)
    private static let quote = try! NSRegularExpression(pattern: "^>.*$", options: .anchorsMatchLines)
    private static let listMarker = try! NSRegularExpression(pattern: "^[ \\t]*([-*+]|\\d+[.)])(?=[ \\t])", options: .anchorsMatchLines)
    /// Group 1: the marker ("- [ ]"); group 2: the box's content; group 3: the item text.
    private static let checkbox = try! NSRegularExpression(pattern: "^[ \\t]*([-*+][ \\t]+\\[( |x|X)\\])(.*)$", options: .anchorsMatchLines)
    private static let link = try! NSRegularExpression(pattern: "\\[\\[([^\\[\\]\\n]+)\\]\\]")
    private static let strong = try! NSRegularExpression(pattern: "(\\*\\*|__)(?=\\S)(.+?)(?<=\\S)\\1")
    private static let emphasis = try! NSRegularExpression(pattern: "(?<![*_\\w])([*_])(?=\\S)([^*_\\n]+?)(?<=\\S)\\1(?![*_\\w])")
    private static let inlineCode = try! NSRegularExpression(pattern: "`[^`\\n]+`")
    private static let codeFence = try! NSRegularExpression(pattern: "^```[^\\n]*\\n[\\s\\S]*?^```[ \\t]*$", options: .anchorsMatchLines)
    private static let firstLine = try! NSRegularExpression(pattern: "^[ \\t]*\\S.*$", options: .anchorsMatchLines)

    /// Every checklist marker, and whether it's checked.
    static func checkboxMarkers(in string: String) -> [(range: NSRange, checked: Bool)] {
        let ns = string as NSString
        return checkbox.matches(in: string, range: NSRange(location: 0, length: ns.length)).map { match in
            (match.range(at: 1), ns.substring(with: match.range(at: 2)) != " ")
        }
    }

    /// Every `[[link]]`, with the title inside it.
    static func links(in string: String) -> [(range: NSRange, title: String)] {
        let ns = string as NSString
        return link.matches(in: string, range: NSRange(location: 0, length: ns.length)).map { match in
            (match.range, ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces))
        }
    }

    static func apply(to textView: UITextView, highlightFirstLineAsTitle: Bool = true, fixedLineHeight: CGFloat? = nil) {
        // Restyling during IME composition (e.g. Japanese input) breaks it.
        guard textView.markedTextRange == nil else { return }
        let storage = textView.textStorage
        let string = storage.string
        let full = NSRange(location: 0, length: (string as NSString).length)
        let selection = textView.selectedRange
        let body = bodyFont
        let baseAttributes: [NSAttributedString.Key: Any] = [.font: body, .foregroundColor: UIColor.label]
        // On ruled paper, new lines are body text.
        let paragraphStyle = fixedLineHeight.map { lineStyle(height: $0, leading: body.leading) }

        storage.beginEditing()
        storage.setAttributes(baseAttributes, range: full)

        heading.enumerateMatches(in: string, range: full) { match, _, _ in
            guard let match else { return }
            let level = match.range(at: 1).length
            storage.addAttribute(.font, value: level <= 2 ? headingFont : subheadingFont, range: match.range)
            storage.addAttribute(.foregroundColor, value: UIColor.secondaryLabel, range: match.range(at: 1))
        }
        quote.enumerateMatches(in: string, range: full) { match, _, _ in
            guard let match else { return }
            storage.addAttribute(.foregroundColor, value: UIColor.secondaryLabel, range: match.range)
        }
        listMarker.enumerateMatches(in: string, range: full) { match, _, _ in
            guard let match else { return }
            storage.addAttribute(.foregroundColor, value: UIColor.tintColor, range: match.range(at: 1))
        }
        checkbox.enumerateMatches(in: string, range: full) { match, _, _ in
            guard let match else { return }
            // The text view draws a circle over the marker.
            storage.addAttribute(.foregroundColor, value: UIColor.clear, range: match.range(at: 1))
            if (string as NSString).substring(with: match.range(at: 2)) != " " {
                storage.addAttributes([.foregroundColor: UIColor.secondaryLabel,
                                       .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                                       .strikethroughColor: UIColor.tertiaryLabel], range: match.range(at: 3))
            }
        }
        link.enumerateMatches(in: string, range: full) { match, _, _ in
            guard let match else { return }
            storage.addAttribute(.foregroundColor, value: UIColor.tintColor, range: match.range)
            storage.addAttribute(.foregroundColor, value: UIColor.tertiaryLabel, range: NSRange(location: match.range.location, length: 2))
            storage.addAttribute(.foregroundColor, value: UIColor.tertiaryLabel,
                                 range: NSRange(location: match.range.location + match.range.length - 2, length: 2))
        }
        strong.enumerateMatches(in: string, range: full) { match, _, _ in
            guard let match else { return }
            storage.enumerateAttribute(.font, in: match.range) { value, range, _ in
                storage.addAttribute(.font, value: boldVersion((value as? UIFont) ?? body), range: range)
            }
        }
        emphasis.enumerateMatches(in: string, range: full) { match, _, _ in
            guard let match else { return }
            storage.enumerateAttribute(.font, in: match.range) { value, range, _ in
                storage.addAttribute(.font, value: italic((value as? UIFont) ?? body), range: range)
            }
        }
        inlineCode.enumerateMatches(in: string, range: full) { match, _, _ in
            guard let match else { return }
            storage.addAttributes([.font: monoFont, .foregroundColor: UIColor.systemPink], range: match.range)
        }
        codeFence.enumerateMatches(in: string, range: full) { match, _, _ in
            guard let match else { return }
            storage.addAttributes([.font: monoFont, .foregroundColor: UIColor.secondaryLabel], range: match.range)
        }
        if highlightFirstLineAsTitle, let title = firstLine.firstMatch(in: string, range: full) {
            storage.addAttribute(.font, value: titleFont, range: title.range)
        }
        if let fixedLineHeight {
            lockLines(of: storage, to: fixedLineHeight, emptyLineLeading: body.leading)
        }
        storage.endEditing()

        // Keep typing in the style of the text before the caret (title,
        // heading...) so the caret doesn't shrink on every keystroke; a new
        // line starts in body style. Never inherit an invisible checklist
        // marker's color or a checked item's strikethrough.
        let caret = selection.location
        let nsString = string as NSString
        if caret > 0, caret <= nsString.length, nsString.character(at: caret - 1) != 0x0A {
            let attributes = storage.attributes(at: caret - 1, effectiveRange: nil)
            let color = attributes[.foregroundColor] as? UIColor
            var typing: [NSAttributedString.Key: Any] = [
                .font: attributes[.font] ?? body,
                .foregroundColor: color == UIColor.clear || color == nil ? UIColor.label : color!,
            ]
            if let paragraphStyle { typing[.paragraphStyle] = paragraphStyle }
            textView.typingAttributes = typing
        } else {
            var typing: [NSAttributedString.Key: Any] = [.font: body, .foregroundColor: UIColor.label]
            if let paragraphStyle { typing[.paragraphStyle] = paragraphStyle }
            textView.typingAttributes = typing
        }
        if textView.selectedRange != selection { textView.selectedRange = selection }
    }

    /// Makes every line exactly `height` tall, so it sits on the paper's ruling.
    ///
    /// TextKit adds the largest leading among a line's fonts on top of the
    /// paragraph's line height (1.7 pt for 17 pt body text), which made text
    /// drift below the ruling line after line. So each paragraph gets its line
    /// height minus the largest leading of its fonts: body text, headings and
    /// code blocks (whose fonts have different leading) all land exactly on
    /// the ruling.
    private static func lockLines(of storage: NSTextStorage, to height: CGFloat, emptyLineLeading: CGFloat) {
        let string = storage.string as NSString
        var styles: [CGFloat: NSParagraphStyle] = [:]
        string.enumerateSubstrings(in: NSRange(location: 0, length: string.length),
                                   options: [.byParagraphs, .substringNotRequired]) { _, paragraph, enclosing, _ in
            var leading: CGFloat
            if paragraph.length == 0 {
                let font = enclosing.length > 0
                    ? storage.attribute(.font, at: enclosing.location, effectiveRange: nil) as? UIFont
                    : nil
                leading = font?.leading ?? emptyLineLeading
            } else {
                leading = 0
                storage.enumerateAttribute(.font, in: paragraph) { value, _, _ in
                    leading = max(leading, (value as? UIFont)?.leading ?? emptyLineLeading)
                }
            }
            let style = styles[leading] ?? lineStyle(height: height, leading: leading)
            styles[leading] = style
            storage.addAttribute(.paragraphStyle, value: style, range: enclosing)
        }
    }

    private static func lineStyle(height: CGFloat, leading: CGFloat) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = max(1, height - leading)
        style.maximumLineHeight = max(1, height - leading)
        return style
    }
}
