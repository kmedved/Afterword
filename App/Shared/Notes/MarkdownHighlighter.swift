#if os(iOS) || os(macOS)
#if os(iOS)
import UIKit

typealias PlatformFont = UIFont
typealias PlatformColor = UIColor
typealias PlatformFontDescriptor = UIFontDescriptor
#else
import AppKit

typealias PlatformFont = NSFont
typealias PlatformColor = NSColor
typealias PlatformFontDescriptor = NSFontDescriptor
#endif

/// Light Markdown styling while you type. The text stays plain Markdown; only
/// on-screen attributes change. The first non-empty line is the note's title.
///
/// Checklist markers (`- [ ]`, `- [x]`) are drawn invisible; the text view
/// puts a circle over them. `[[Note title]]` links are tinted.
@MainActor
enum MarkdownHighlighter {
    /// The typeface chosen in Settings (system, serif or monospaced).
    static var design: PlatformFontDescriptor.SystemDesign = .default

    #if os(iOS)
    static let labelColor = UIColor.label
    static let secondaryColor = UIColor.secondaryLabel
    static let tertiaryColor = UIColor.tertiaryLabel
    static let accentColor = UIColor.tintColor
    #else
    static let labelColor = NSColor.labelColor
    static let secondaryColor = NSColor.secondaryLabelColor
    static let tertiaryColor = NSColor.tertiaryLabelColor
    static let accentColor = NSColor.controlAccentColor
    #endif

    static var bodyFont: PlatformFont { font(.body) }

    /// The title above the page, in the note's typeface.
    static var titleCanvasFont: PlatformFont { sized(PlatformFont.systemFont(ofSize: 28), 28) }

    /// The spacing of Ruled and Grid paper. Each line of text is exactly this
    /// tall on those papers, so it stays on the ruling (see `style`).
    static var ruledLineHeight: CGFloat { ceil(lineHeight(of: bodyFont) * 1.18) }

    static func lineHeight(of font: PlatformFont) -> CGFloat {
        #if os(iOS)
        font.lineHeight
        #else
        font.ascender - font.descender + font.leading
        #endif
    }

    private static var titleFont: PlatformFont { font(.title2, bold: true) }
    private static var headingFont: PlatformFont { font(.title3, bold: true) }
    private static var subheadingFont: PlatformFont { font(.headline, bold: true) }
    private static var monoFont: PlatformFont {
        #if os(iOS)
        UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 16, weight: .regular))
        #else
        .monospacedSystemFont(ofSize: bodyFont.pointSize - 1, weight: .regular)
        #endif
    }

    #if os(iOS)
    private static func font(_ style: UIFont.TextStyle, bold: Bool = false) -> UIFont {
        let font = sized(UIFont(descriptor: .preferredFontDescriptor(withTextStyle: style), size: 0), 0)
        return bold ? adding(.traitBold, to: font) : font
    }

    private static func sized(_ font: UIFont, _ size: CGFloat) -> UIFont {
        UIFont(descriptor: font.fontDescriptor.withDesign(design) ?? font.fontDescriptor, size: size)
    }

    private static func adding(_ trait: UIFontDescriptor.SymbolicTraits, to font: UIFont) -> UIFont {
        guard let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(trait)) else { return font }
        return UIFont(descriptor: descriptor, size: 0)
    }

    private static func italic(_ font: UIFont) -> UIFont { adding(.traitItalic, to: font) }
    private static func boldVersion(_ font: UIFont) -> UIFont { adding(.traitBold, to: font) }
    #else
    /// The Mac's own text styles are small for a page of writing.
    private static func font(_ style: NSFont.TextStyle, bold: Bool = false) -> NSFont {
        let size: CGFloat = switch style {
        case .title2: 22
        case .title3: 19
        case .headline: 16
        default: 15
        }
        return sized(.systemFont(ofSize: size, weight: bold ? .bold : .regular), size)
    }

    private static func sized(_ font: NSFont, _ size: CGFloat) -> NSFont {
        font.fontDescriptor.withDesign(design).flatMap { NSFont(descriptor: $0, size: size) } ?? font
    }

    private static func adding(_ trait: NSFontDescriptor.SymbolicTraits, to font: NSFont) -> NSFont {
        let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(trait))
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }

    private static func italic(_ font: NSFont) -> NSFont { adding(.italic, to: font) }
    private static func boldVersion(_ font: NSFont) -> NSFont { adding(.bold, to: font) }
    #endif

    private static let heading = try! NSRegularExpression(pattern: "^(#{1,6})[ \\t]+.*$", options: .anchorsMatchLines)
    private static let quote = try! NSRegularExpression(pattern: "^>.*$", options: .anchorsMatchLines)
    private static let listMarker = try! NSRegularExpression(pattern: "^[ \\t]*([-*+]|\\d+[.)])(?=[ \\t])", options: .anchorsMatchLines)
    /// Group 1: the marker ("- [ ]"); group 2: the box's content; group 3: the item text.
    private static let checkbox = try! NSRegularExpression(pattern: "^[ \\t]*([-*+][ \\t]+\\[( |x|X)\\])[ \\t]*(.*)$", options: .anchorsMatchLines)
    private static let link = try! NSRegularExpression(pattern: "\\[\\[([^\\[\\]\\n]+)\\]\\]")
    private static let strong = try! NSRegularExpression(pattern: "(\\*\\*|__)(?=\\S)(.+?)(?<=\\S)\\1")
    private static let emphasis = try! NSRegularExpression(pattern: "(?<![*_\\w])([*_])(?=\\S)([^*_\\n]+?)(?<=\\S)\\1(?![*_\\w])")
    private static let inlineCode = try! NSRegularExpression(pattern: "`[^`\\n]+`")
    private static let codeFence = try! NSRegularExpression(pattern: "^```[^\\n]*\\n[\\s\\S]*?^```[ \\t]*$", options: .anchorsMatchLines)
    private static let firstLine = try! NSRegularExpression(pattern: "^[ \\t]*\\S.*$", options: .anchorsMatchLines)

    private static var uncheckedKern: CGFloat {
        let attributes = [NSAttributedString.Key.font: bodyFont]
        return ("x" as NSString).size(withAttributes: attributes).width - (" " as NSString).size(withAttributes: attributes).width
    }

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

    /// Styles the whole text. Never during IME composition (e.g. Japanese input), which it breaks.
    static func style(_ storage: NSTextStorage, highlightFirstLineAsTitle: Bool = false, fixedLineHeight: CGFloat? = nil) {
        let string = storage.string
        let full = NSRange(location: 0, length: (string as NSString).length)
        let body = bodyFont
        let baseAttributes: [NSAttributedString.Key: Any] = [.font: body, .foregroundColor: labelColor]

        storage.beginEditing()
        storage.setAttributes(baseAttributes, range: full)

        heading.enumerateMatches(in: string, range: full) { match, _, _ in
            guard let match else { return }
            let level = match.range(at: 1).length
            storage.addAttribute(.font, value: level <= 2 ? headingFont : subheadingFont, range: match.range)
            storage.addAttribute(.foregroundColor, value: secondaryColor, range: match.range(at: 1))
        }
        quote.enumerateMatches(in: string, range: full) { match, _, _ in
            guard let match else { return }
            storage.addAttribute(.foregroundColor, value: secondaryColor, range: match.range)
        }
        listMarker.enumerateMatches(in: string, range: full) { match, _, _ in
            guard let match else { return }
            storage.addAttribute(.foregroundColor, value: accentColor, range: match.range(at: 1))
        }
        checkbox.enumerateMatches(in: string, range: full) { match, _, _ in
            guard let match else { return }
            // The text view draws a circle over the marker.
            storage.addAttribute(.foregroundColor, value: PlatformColor.clear, range: match.range(at: 1))
            if (string as NSString).substring(with: match.range(at: 2)) != " " {
                storage.addAttributes([.foregroundColor: secondaryColor,
                                       .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                                       .strikethroughColor: tertiaryColor], range: match.range(at: 3))
            } else {
                // As wide as an "x", so checked and unchecked items line up.
                storage.addAttribute(.kern, value: uncheckedKern, range: match.range(at: 2))
            }
        }
        link.enumerateMatches(in: string, range: full) { match, _, _ in
            guard let match else { return }
            storage.addAttribute(.foregroundColor, value: accentColor, range: match.range)
            storage.addAttribute(.foregroundColor, value: tertiaryColor, range: NSRange(location: match.range.location, length: 2))
            storage.addAttribute(.foregroundColor, value: tertiaryColor,
                                 range: NSRange(location: match.range.location + match.range.length - 2, length: 2))
        }
        strong.enumerateMatches(in: string, range: full) { match, _, _ in
            guard let match else { return }
            storage.enumerateAttribute(.font, in: match.range) { value, range, _ in
                storage.addAttribute(.font, value: boldVersion((value as? PlatformFont) ?? body), range: range)
            }
        }
        emphasis.enumerateMatches(in: string, range: full) { match, _, _ in
            guard let match else { return }
            storage.enumerateAttribute(.font, in: match.range) { value, range, _ in
                storage.addAttribute(.font, value: italic((value as? PlatformFont) ?? body), range: range)
            }
        }
        inlineCode.enumerateMatches(in: string, range: full) { match, _, _ in
            guard let match else { return }
            storage.addAttributes([.font: monoFont, .foregroundColor: PlatformColor.systemPink], range: match.range)
        }
        codeFence.enumerateMatches(in: string, range: full) { match, _, _ in
            guard let match else { return }
            storage.addAttributes([.font: monoFont, .foregroundColor: secondaryColor], range: match.range)
        }
        #if os(macOS)
        for range in checkboxMarkers(in: string).map(\.range) + links(in: string).map(\.range) {
            storage.addAttribute(.cursor, value: NSCursor.pointingHand, range: range)
        }
        #endif
        if highlightFirstLineAsTitle, let title = firstLine.firstMatch(in: string, range: full) {
            storage.addAttribute(.font, value: titleFont, range: title.range)
        }
        if let fixedLineHeight {
            lockLines(of: storage, to: fixedLineHeight, emptyLineLeading: body.leading)
        }
        storage.endEditing()
    }

    /// Keeps typing in the style of the text before the caret (a heading, bold), so the caret doesn't change size on every
    /// keystroke. A new line starts as body text. Never an invisible checklist marker's color or a checked item's
    /// strikethrough.
    static func typingAttributes(at caret: Int, in storage: NSTextStorage, fixedLineHeight: CGFloat? = nil) -> [NSAttributedString.Key: Any] {
        let body = bodyFont
        var typing: [NSAttributedString.Key: Any] = [.font: body, .foregroundColor: labelColor]
        if let fixedLineHeight { typing[.paragraphStyle] = lineStyle(height: fixedLineHeight, leading: body.leading) }
        let string = storage.string as NSString
        guard caret > 0, caret <= string.length, string.character(at: caret - 1) != 0x0A else { return typing }
        let before = storage.attributes(at: caret - 1, effectiveRange: nil)
        typing[.font] = before[.font] ?? body
        if let color = before[.foregroundColor] as? PlatformColor, color != .clear { typing[.foregroundColor] = color }
        return typing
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
                    ? storage.attribute(.font, at: enclosing.location, effectiveRange: nil) as? PlatformFont
                    : nil
                leading = font?.leading ?? emptyLineLeading
            } else {
                leading = 0
                storage.enumerateAttribute(.font, in: paragraph) { value, _, _ in
                    leading = max(leading, (value as? PlatformFont)?.leading ?? emptyLineLeading)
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
#endif
