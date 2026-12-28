// SPDX-License-Identifier: GPL-3.0-or-later
// From DARKO Notes (DEC-113).

import SwiftUI
import UIKit

/// Visual tokens for the OneNote-inspired binder, pages list, and paper canvas.
enum BinderPalette {
    /// Pure black in dark mode, crisp white in light mode — used behind section and page lists.
    static let listCanvas = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? .black : .systemBackground
    })

    /// Elevated bar right below the navigation bar (`Sections`, `Library`).
    static let subheaderFill = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x1C / 255, green: 0x1C / 255, blue: 0x1E / 255, alpha: 1)
            : UIColor(red: 0xF2 / 255, green: 0xF2 / 255, blue: 0xF7 / 255, alpha: 1)
    })

    /// Calm warm charcoal in dark mode, clean white paper in light mode — page editor canvas.
    static let pageCanvasUIColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x1B / 255, green: 0x1B / 255, blue: 0x1B / 255, alpha: 1)
            : .systemBackground
    }

    static let pageCanvas = Color(uiColor: pageCanvasUIColor)

    /// Crisp 1px rule directly beneath the page title.
    static let pageRule = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1, alpha: 0.22)
            : UIColor(white: 0, alpha: 0.16)
    })

    /// Subtle ink for ruled and grid paper backgrounds on the writing canvas.
    static let paperLineUIColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1, alpha: 0.075)
            : UIColor(white: 0, alpha: 0.07)
    }

    /// The round New Note button, in Afterword's teal.
    static let fabFill = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.07, green: 0.50, blue: 0.47, alpha: 1)
            : UIColor(red: 0.03, green: 0.46, blue: 0.43, alpha: 1)
    })

    /// Quiet surface for secondary cards (Pinned cards on Home, floating pill backdrops).
    static let cardFill = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x16 / 255, green: 0x16 / 255, blue: 0x18 / 255, alpha: 1)
            : UIColor(red: 0xF5 / 255, green: 0xF5 / 255, blue: 0xF7 / 255, alpha: 1)
    })

    /// Marks the page open in the right column when the list and page sit side by side.
    static let selectedRow = libraryTint.opacity(0.16)

    /// A page row's background: highlighted when it's the page open next to the list.
    static func pageRow(selected: Bool) -> Color {
        selected ? selectedRow : listCanvas
    }

    static let cardBorder = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1, alpha: 0.09)
            : UIColor(white: 0, alpha: 0.07)
    })

    /// Warm sticky-note yellow tab for Quick Notes (unfiled).
    static let quickNoteTab = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0xE6 / 255, green: 0xC2 / 255, blue: 0x4C / 255, alpha: 1)
            : UIColor(red: 0xD8 / 255, green: 0xA8 / 255, blue: 0x1A / 255, alpha: 1)
    })

    /// Stacked neutral front/back tones for section-group tabs.
    static let groupTabFront = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0xB8 / 255, green: 0xB8 / 255, blue: 0xBD / 255, alpha: 1)
            : UIColor(red: 0x8E / 255, green: 0x8E / 255, blue: 0x93 / 255, alpha: 1)
    })

    static let groupTabMid = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x6E / 255, green: 0x6E / 255, blue: 0x73 / 255, alpha: 1)
            : UIColor(red: 0xAE / 255, green: 0xAE / 255, blue: 0xB2 / 255, alpha: 1)
    })

    static let groupTabBack = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x44 / 255, green: 0x44 / 255, blue: 0x48 / 255, alpha: 1)
            : UIColor(red: 0xC7 / 255, green: 0xC7 / 255, blue: 0xCC / 255, alpha: 1)
    })

    static func dynamicHex(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        })
    }
}

/// Physical vertical binder divider tab on the left edge of a section row.
/// Top-level sections sit flush-left with rounded right corners; nested sections
/// under a group are indented with rounded left corners and a flat right edge.
struct SectionTabGlyph: View {
    enum Style {
        case flushLeft
        case nested
    }

    let color: Color
    let style: Style

    var body: some View {
        switch style {
        case .flushLeft:
            UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 5,
                topTrailingRadius: 5,
                style: .continuous
            )
            .fill(color)
            .frame(width: 12, height: 38)
        case .nested:
            UnevenRoundedRectangle(
                topLeadingRadius: 5,
                bottomLeadingRadius: 5,
                bottomTrailingRadius: 1,
                topTrailingRadius: 1,
                style: .continuous
            )
            .fill(color)
            .frame(width: 10, height: 36)
        }
    }
}

/// Stacked overlapping binder-group tab flush on the left edge, indicating a
/// section group that contains child sections.
struct SectionGroupTabGlyph: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 4,
                topTrailingRadius: 4,
                style: .continuous
            )
            .fill(BinderPalette.groupTabBack)
            .frame(width: 12, height: 32)
            .offset(y: 8)

            UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 4,
                topTrailingRadius: 4,
                style: .continuous
            )
            .fill(BinderPalette.groupTabMid)
            .frame(width: 12, height: 32)
            .offset(y: 4)

            UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 5,
                topTrailingRadius: 5,
                style: .continuous
            )
            .fill(BinderPalette.groupTabFront)
            .frame(width: 12, height: 32)
        }
        .frame(width: 12, height: 40, alignment: .topLeading)
    }
}

/// Full-width elevated strip beneath the navigation bar (`Sections`, `Library`).
struct BinderSubheaderBar<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 16)
        .frame(height: 38)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BinderPalette.subheaderFill)
    }
}

extension BinderSubheaderBar where Trailing == EmptyView {
    init(title: String) {
        self.title = title
        self.trailing = EmptyView()
    }
}

/// Horizontal colored section tab switcher shown at the top of a section when it
/// has sibling sections in the same group, letting you switch sections in one tap.
struct SectionTabStrip: View {
    struct TabItem: Identifiable, Hashable {
        let id: UUID
        let name: String
        let color: String?
    }

    let tabs: [TabItem]
    let activeID: UUID
    let onSelect: (UUID) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(tabs) { tab in
                        let selected = tab.id == activeID
                        let tint = TopicStyle.color(tab.color)
                        Button {
                            guard !selected else { return }
                            Haptics.selection()
                            onSelect(tab.id)
                        } label: {
                            HStack(spacing: 6) {
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(tint)
                                    .frame(width: 4, height: 16)
                                Text(tab.name)
                                    .font(.subheadline.weight(selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? .primary : .secondary)
                                    .lineLimit(1)
                            }
                            .padding(.leading, 8)
                            .padding(.trailing, 12)
                            .frame(height: 32)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(selected ? tint.opacity(0.20) : BinderPalette.cardFill)
                            )
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(selected ? tint.opacity(0.65) : BinderPalette.cardBorder, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .id(tab.id)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .background(BinderPalette.listCanvas)
            .onAppear { proxy.scrollTo(activeID, anchor: .center) }
            .onChange(of: activeID) { _, newID in
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(newID, anchor: .center)
                }
            }
        }
    }
}

/// OneNote-style floating bottom-right vertical quick-action stack above the
/// round `+` button.
struct FloatingCreateStack: View {
    var onCamera: (() -> Void)?
    var onPhotoLibrary: (() -> Void)?
    var onChecklist: (() -> Void)?
    var onFile: (() -> Void)?
    let onNewNote: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            if let onCamera, let onPhotoLibrary {
                Menu {
                    Button("Take Photo", systemImage: "camera", action: onCamera)
                    Button("Photo Library", systemImage: "photo.on.rectangle", action: onPhotoLibrary)
                } label: {
                    quickActionGlyph("camera")
                }
                .accessibilityLabel("New Photo Note")
            } else if let onPhotoLibrary {
                quickAction("camera", label: "New Photo Note", action: onPhotoLibrary)
            } else if let onCamera {
                quickAction("camera", label: "New Photo Note", action: onCamera)
            }
            if let onChecklist {
                quickAction("checkmark.square", label: "New Checklist", action: onChecklist)
            }
            if let onFile {
                quickAction("paperclip", label: "New File Note", action: onFile)
            }
            Button(action: onNewNote) {
                Image(systemName: "plus")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(BinderPalette.fabFill, in: Circle())
                    .shadow(color: .black.opacity(0.28), radius: 8, y: 4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("New Note")
        }
        .padding(.trailing, 18)
        .padding(.bottom, 14)
    }

    private func quickAction(_ systemImage: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            quickActionGlyph(systemImage)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func quickActionGlyph(_ systemImage: String) -> some View {
        Image(systemName: systemImage)
            .font(.system(size: 19, weight: .regular))
            .foregroundStyle(.primary.opacity(0.9))
            .frame(width: 40, height: 40)
            .background(BinderPalette.listCanvas.opacity(0.82), in: Circle())
            .overlay(Circle().strokeBorder(BinderPalette.cardBorder, lineWidth: 0.5))
    }
}

/// Lossless split/join between OneNote's separate Title + Body UI fields and
/// VaultCore's single Markdown `NoteContent.text` string.
enum NoteText {
    /// Splits `text` at the first newline into `(title, body)`.
    static func split(_ text: String) -> (title: String, body: String) {
        guard let newline = text.firstIndex(of: "\n") else {
            return (text, "")
        }
        let title = String(text[..<newline])
        let body = String(text[text.index(after: newline)...])
        return (title, body)
    }

    /// Rejoins `title` and `body` into `NoteContent.text`.
    /// An empty title with a non-empty body keeps a leading newline so reopening
    /// preserves the empty title field instead of promoting line 1 into the title.
    static func join(title: String, body: String) -> String {
        if title.isEmpty && body.isEmpty { return "" }
        if body.isEmpty { return title }
        return title + "\n" + body
    }

    private static let shortDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .none
        return f
    }()

    private static let shortTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    /// Locale-aware OneNote page canvas date & time pair (follows region & 12h/24h setting).
    static func pageDateAndTime(ms: Int64) -> (date: String, time: String) {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        return (shortDateFormatter.string(from: date), shortTimeFormatter.string(from: date))
    }
}
