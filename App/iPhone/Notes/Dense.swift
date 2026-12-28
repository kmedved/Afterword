// SPDX-License-Identifier: GPL-3.0-or-later
// From DARKO Notes (DEC-113).

import SwiftUI
import UIKit

/// Compact list styling shared by every screen: plain full-width rows with
/// hairline dividers, small section labels, and short metadata lines.
enum Dense {
    static let rowInsets = EdgeInsets(top: 7, leading: 16, bottom: 7, trailing: 16)
    static let compactRowInsets = EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16)
    static let minRowHeight: CGFloat = 30
    /// Width of the icon column in topic and library rows, so names line up.
    static let iconWidth: CGFloat = 20
}

extension View {
    /// A plain list with tight rows.
    func denseList() -> some View {
        listStyle(.plain)
            .environment(\.defaultMinListRowHeight, Dense.minRowHeight)
    }

    func denseRow(compact: Bool = false) -> some View {
        listRowInsets(compact ? Dense.compactRowInsets : Dense.rowInsets)
    }

    /// A section label placed as an ordinary row. List section headers in a
    /// plain list add tall gaps; a row keeps the label tight against its rows.
    func denseHeaderRow(first: Bool = false) -> some View {
        listRowInsets(EdgeInsets(top: first ? 6 : 16, leading: 16, bottom: 2, trailing: 16))
            .listRowSeparator(.hidden)
    }
}

/// A small section label with an optional count and trailing control.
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
        self.title = title
        self.count = count
        self.trailing = EmptyView()
    }
}

/// Lays children out left to right, wrapping onto new lines, so every chip
/// stays visible without horizontal scrolling.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            let width = min(size.width, maxWidth)
            if x > 0 && x + width > maxWidth {
                y += lineHeight + lineSpacing
                x = 0
                lineHeight = 0
            }
            x += width + spacing
            widest = max(widest, x - spacing)
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: proposal.width ?? widest, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            let width = min(size.width, bounds.width)
            if x > bounds.minX && x + width > bounds.maxX {
                y += lineHeight + lineSpacing
                x = bounds.minX
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: width, height: size.height))
            x += width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

/// Light taps for actions that change something.
@MainActor
enum Haptics {
    /// Creating, pinning, toggling a checkbox.
    static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    /// Picking from a list of suggestions.
    static func selection() { UISelectionFeedbackGenerator().selectionChanged() }
    /// Something finished: unlocked, saved a capture.
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    /// Something destructive happened.
    static func warning() { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
}

extension Date {
    /// "Nov 28" this year, "Nov 28, 2024" otherwise.
    var shortDay: String {
        if Calendar.current.isDate(self, equalTo: .now, toGranularity: .year) {
            return formatted(.dateTime.month(.abbreviated).day())
        }
        return formatted(.dateTime.month(.abbreviated).day().year())
    }

    /// "<1m", "5m", "3h", "4d", then "Nov 12", then "Nov 2024".
    var compactRelative: String {
        let seconds = max(0, Date.now.timeIntervalSince(self))
        if seconds < 60 { return "<1m" }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        if days < 30 { return "\(days)d" }
        if Calendar.current.isDate(self, equalTo: .now, toGranularity: .year) {
            return formatted(.dateTime.month(.abbreviated).day())
        }
        return formatted(.dateTime.month(.abbreviated).year())
    }
}
