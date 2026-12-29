#if os(iOS) || os(macOS)
import AfterwordCore
import SwiftUI

/// The colors of the binder, its page lists and the page itself.
enum BinderPalette {
    #if os(iOS)
    static let tint = libraryTint
    static let fill = Color(uiColor: .tertiarySystemFill)
    static let separator = Color(uiColor: .separator)
    /// Behind lists of sections and pages: pure black in dark mode.
    static let listCanvas = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? .black : .systemBackground })
    /// The page: warm charcoal in dark mode, white paper in light mode.
    static let pageCanvasColor = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0x1B / 255, alpha: 1) : .systemBackground }
    static let pageCanvas = Color(uiColor: pageCanvasColor)
    #else
    static let tint = Color.accentColor
    static let fill = Color(nsColor: .quaternarySystemFill)
    static let separator = Color(nsColor: .separatorColor)
    static let listCanvas = Color.clear
    static let pageCanvas = Color(nsColor: .textBackgroundColor)
    #endif

    /// The bar over a list of sections.
    static let subheaderFill = dynamic(light: 0xF2F2F7, dark: 0x1C1C1E)
    /// The rule under the page title.
    static let pageRule = ink(light: 0.16, dark: 0.22)
    /// The lines of ruled and grid paper.
    static let paperLineColor = platformInk(light: 0.07, dark: 0.075)
    /// The round New Note button.
    static let fabFill = dynamic(light: 0x08756E, dark: 0x128078)
    /// Behind pinned pages and quiet pills.
    static let cardFill = dynamic(light: 0xF5F5F7, dark: 0x161618)
    static let cardBorder = ink(light: 0.07, dark: 0.09)
    /// The sticky-note tab of Quick Notes.
    static let quickNoteTab = dynamic(light: 0xD8A81A, dark: 0xE6C24C)
    /// The three stacked tabs of a section group, front to back.
    static let groupTabs = [
        dynamic(light: 0x8E8E93, dark: 0xB8B8BD), dynamic(light: 0xAEAEB2, dark: 0x6E6E73), dynamic(light: 0xC7C7CC, dark: 0x444448),
    ]

    /// A page row, marked when its page is open beside the list.
    static func pageRow(selected: Bool) -> Color { selected ? tint.opacity(0.16) : listCanvas }

    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        func color(_ hex: UInt32) -> PlatformColor {
            PlatformColor(
                red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1
            )
        }
        return Color(platform: platformDynamic(light: color(light), dark: color(dark)))
    }

    private static func ink(light: CGFloat, dark: CGFloat) -> Color { Color(platform: platformInk(light: light, dark: dark)) }

    private static func platformInk(light: CGFloat, dark: CGFloat) -> PlatformColor {
        platformDynamic(light: PlatformColor(white: 0, alpha: light), dark: PlatformColor(white: 1, alpha: dark))
    }

    private static func platformDynamic(light: PlatformColor, dark: PlatformColor) -> PlatformColor {
        #if os(iOS)
        UIColor { $0.userInterfaceStyle == .dark ? dark : light }
        #else
        NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light }
        #endif
    }
}

private extension Color {
    init(platform color: PlatformColor) {
        #if os(iOS)
        self.init(uiColor: color)
        #else
        self.init(nsColor: color)
        #endif
    }
}

/// Icons and colors of topics. A color is stored by name, so it adapts to light and dark.
enum TopicStyle {
    static let colors: [(token: String, color: Color)] = [
        ("blue", BinderPalette.dynamic(light: 0x1F78D1, dark: 0x2890EA)),
        ("indigo", BinderPalette.dynamic(light: 0x5B52D6, dark: 0x7A70F5)),
        ("purple", BinderPalette.dynamic(light: 0x8F4EC6, dark: 0xB77CE8)),
        ("pink", BinderPalette.dynamic(light: 0xD62480, dark: 0xEC3295)),
        ("red", BinderPalette.dynamic(light: 0xD94552, dark: 0xE55D67)),
        ("orange", BinderPalette.dynamic(light: 0xDC6214, dark: 0xEC741E)),
        ("amber", BinderPalette.dynamic(light: 0xB89162, dark: 0xCFA87A)),
        ("green", BinderPalette.dynamic(light: 0x1F9E4A, dark: 0x26C15B)),
        ("teal", BinderPalette.dynamic(light: 0x247A7B, dark: 0x358C8E)),
        ("gray", BinderPalette.dynamic(light: 0x787D86, dark: 0x8B919A)),
    ]

    static let icons = [
        "number", "folder", "lightbulb", "star", "heart", "book", "briefcase", "chart.line.uptrend.xyaxis",
        "dollarsign.circle", "fork.knife", "cup.and.saucer", "sportscourt", "figure.run", "airplane", "car",
        "house", "cart", "gift", "person.2", "film", "music.note", "gamecontroller", "leaf", "pawprint",
        "graduationcap", "wrench.and.screwdriver", "stethoscope", "flag",
    ]

    static func color(_ token: String?) -> Color { colors.first { $0.token == token }?.color ?? BinderPalette.tint }
    static func icon(_ name: String?) -> String { name ?? "number" }
}

/// Light taps for actions that change something. The Mac has none.
@MainActor
enum Haptics {
    #if os(iOS)
    /// Creating, pinning, ticking a checkbox.
    static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    /// Choosing from a list.
    static func selection() { UISelectionFeedbackGenerator().selectionChanged() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    /// Something was erased.
    static func warning() { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
    #else
    static func tap() {}
    static func selection() {}
    static func success() {}
    static func warning() {}
    #endif
}

extension Date {
    /// "Nov 28" this year, "Nov 28, 2024" otherwise.
    var shortDay: String {
        Calendar.current.isDate(self, equalTo: .now, toGranularity: .year)
            ? formatted(.dateTime.month(.abbreviated).day())
            : formatted(.dateTime.month(.abbreviated).day().year())
    }

    /// "<1m", "5m", "3h", "4d", then "Nov 12", then "Nov 2024".
    var compactRelative: String {
        let minutes = Int(max(0, Date.now.timeIntervalSince(self)) / 60)
        if minutes < 1 { return "<1m" }
        if minutes < 60 { return "\(minutes)m" }
        if minutes < 24 * 60 { return "\(minutes / 60)h" }
        if minutes < 30 * 24 * 60 { return "\(minutes / (24 * 60))d" }
        return Calendar.current.isDate(self, equalTo: .now, toGranularity: .year)
            ? formatted(.dateTime.month(.abbreviated).day())
            : formatted(.dateTime.month(.abbreviated).year())
    }
}

// MARK: - Tabs

/// The divider tab at the left of a section: flush with the edge, or set in for one inside a group.
struct SectionTabGlyph: View {
    let color: Color
    var isNested = false

    var body: some View {
        UnevenRoundedRectangle(
            topLeadingRadius: isNested ? 5 : 0, bottomLeadingRadius: isNested ? 5 : 0,
            bottomTrailingRadius: isNested ? 1 : 5, topTrailingRadius: isNested ? 1 : 5, style: .continuous
        )
        .fill(color)
        .frame(width: isNested ? 10 : 12, height: isNested ? 36 : 38)
    }
}

/// The stacked tabs of a section that has sections inside.
struct SectionGroupTabGlyph: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach([2, 1, 0], id: \.self) { depth in
                UnevenRoundedRectangle(bottomTrailingRadius: 5, topTrailingRadius: 5, style: .continuous)
                    .fill(BinderPalette.groupTabs[depth])
                    .frame(width: 12, height: 32)
                    .offset(y: CGFloat(depth) * 4)
            }
        }
        .frame(width: 12, height: 40, alignment: .topLeading)
    }
}

/// A small label over a group of rows, with a count and a control.
struct DenseSectionHeader<Trailing: View>: View {
    let title: String
    var count: Int?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .textCase(.uppercase)
                .kerning(0.4)
                .foregroundStyle(.secondary)
            if let count {
                Text("\(count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 8)
            trailing
                .font(.footnote.weight(.medium))
                .buttonStyle(.borderless)
        }
    }
}

extension DenseSectionHeader where Trailing == EmptyView {
    init(title: String, count: Int? = nil) {
        self.init(title: title, count: count) { EmptyView() }
    }
}

struct Chip: View {
    let text: String
    var systemImage: String?
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 3) {
            if let systemImage { Image(systemName: systemImage).imageScale(.small) }
            if !text.isEmpty { Text(text).lineLimit(1) }
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(tint)
        .padding(.horizontal, 9)
        .frame(minHeight: 28)
        .background(tint.opacity(0.13), in: Capsule())
        .contentShape(Capsule().inset(by: -6))
    }
}

/// A field on a note: "★★★★☆", "✓ Booked", "Price 24", "Visited Nov 28".
struct FieldChip: View {
    let value: NoteFieldValue

    var body: some View {
        Group {
            switch value.data {
            case .rating:
                Text(value.data.displayText).foregroundStyle(.yellow)
            case .bool(let yes):
                Text("\(Image(systemName: yes ? "checkmark" : "xmark")) \(value.name)")
                    .foregroundStyle(yes ? Color.primary : Color.secondary)
            default:
                Text("\(Text(value.name).foregroundStyle(.secondary)) \(NoteFieldFormat.display(value.data))")
            }
        }
        .font(.footnote.weight(.medium))
        .lineLimit(1)
        .padding(.horizontal, 9)
        .frame(minHeight: 28)
        .background(BinderPalette.fill, in: Capsule())
        .contentShape(Capsule().inset(by: -6))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        switch value.data {
        case .rating(let stars): "\(value.name): \(stars) stars"
        case .bool(let yes): "\(value.name): \(yes ? "Yes" : "No")"
        default: "\(value.name): \(NoteFieldFormat.display(value.data))"
        }
    }
}

extension NoteFieldFormat {
    static func icon(_ type: NoteFieldType) -> String {
        switch type {
        case .rating: "star"
        case .number: "number"
        case .date: "calendar"
        case .text: "text.alignleft"
        case .bool: "checkmark.circle"
        case .select: "list.bullet"
        }
    }

    /// A field in a one-line summary: stars, a check, or "Name value".
    static func inline(_ value: NoteFieldValue) -> Text {
        switch value.data {
        case .rating: Text(value.data.displayText).foregroundStyle(.yellow)
        case .bool(let yes): Text("\(yes ? "✓" : "✗") \(value.name)")
        default: Text("\(Text(value.name).foregroundStyle(.tertiary)) \(display(value.data))")
        }
    }

    /// Parts of a one-line summary, with a dot between them.
    static func line(_ parts: [Text]) -> Text? {
        parts.dropFirst().reduce(parts.first) { line, part in line.map { Text("\($0) · \(part)") } }
    }
}
#endif
