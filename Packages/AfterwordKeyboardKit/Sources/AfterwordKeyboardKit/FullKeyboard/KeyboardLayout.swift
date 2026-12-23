import CoreGraphics
import AfterwordCore

enum KeyboardLayer: Equatable, Hashable, Sendable {
    case letters
    case numbers
    case symbols
}

enum KeyboardOrientation: Equatable, Sendable {
    case portrait
    case landscape
}

enum KeyKind: Equatable, Hashable, Sendable {
    /// Inserts its text (letters are stored lowercase; shift decides the case).
    case character(String)
    case shift
    case layerSwitch(KeyboardLayer)
    case delete
    case space
    case returnKey
    case dictate
    case globe
    /// Opens the emoji panel (Settings › Keyboard › Emoji).
    case emoji
}

struct KeyboardKey: Equatable, Sendable {
    let kind: KeyKind
    let row: Int
    /// The drawn keycap.
    let frame: CGRect
    /// The touch target. Hit frames (with `gapHitFrame`) tile the whole key area with no gaps.
    var hitFrame: CGRect
    /// The space bar's band of the gap above it, under row 3's keys over it (`buildKeys`).
    var gapHitFrame: CGRect?
    let label: String
    var character: String? {
        if case .character(let text) = kind { return text }
        return nil
    }

    /// Whether a touch at `point` is this key's.
    func takes(_ point: CGPoint) -> Bool { hitFrame.contains(point) || gapHitFrame?.contains(point) == true }
}

/// The pop-up balloon over a pressed key: a wider bubble joined to the key by a neck.
struct KeyBalloon: Equatable, Sendable {
    /// iOS 27's key pop-up is a bubble floating over the key, not joined to it: 23.3 pt wider
    /// than the key, 65 pt tall, its bottom 3.5 pt above the key's top (iPhone 17e and 17 Pro
    /// simulators). Afterword drew iOS 26's balloon, a 46 pt bubble on a stem that hid the key.
    static let bubbleHeight: CGFloat = 65
    /// The gap between the bubble and the key below it.
    static let neck: CGFloat = 3.5
    static let extraWidth: CGFloat = 23.33
    /// Apple's bubble over row 1 rises above the keyboard; a keyboard extension can't draw
    /// outside its view, so there Afterword's shrinks to the room it has, down to this, and overlaps
    /// the key below that.
    static let minimumBubbleHeight: CGFloat = 50

    let keyFrame: CGRect
    let bubble: CGRect

}

/// Which of Apple's iPhone key planes a screen gets (`KeyboardMetrics.phonePortrait`), by its
/// height in points: Apple's keycaps and rows differ with it (iOS 27.2).
enum KeyboardPhoneSize: Equatable, Sendable {
    /// A Home-button iPhone (the SE, 667 pt).
    case homeButton
    /// 844 to 874 pt (the 17e, 16, 17 and 17 Pro), and anything else under 900 pt.
    case regular
    /// 900 pt and taller (the Air, the Plus and Pro Max sizes).
    case large

    static func current(screenSize: CGSize) -> KeyboardPhoneSize {
        let tall = max(screenSize.width, screenSize.height)
        if tall < 700 { return .homeButton }
        return tall < 900 ? .regular : .large
    }
}

/// Where the keyboard is shown. Every iPhone is `.phone`; the iPhone Duo (a foldable) sets
/// third-party keyboards in an inset platter, with iOS's own band above them, and Apple sizes
/// its keys there for each screen.
enum KeyboardPosture: Equatable, Sendable {
    case phone
    /// The Duo folded: its 466 × 678 pt cover screen, either way up.
    case cover
    /// The Duo unfolded and held upright: the inner screen is wider than tall (951 × 669 pt).
    case unfoldedWide
    /// The Duo unfolded and turned: the inner screen is taller than wide (669 × 951 pt).
    case unfoldedTall

    /// The Duo's model identifier (the simulator's too).
    static let foldableModels: Set<String> = ["iPhone19,4"]

    /// The posture for a screen of `screenSize` points (as it is turned now), on a foldable or not.
    static func current(screenSize: CGSize, isFoldable: Bool) -> KeyboardPosture {
        guard isFoldable else { return .phone }
        guard min(screenSize.width, screenSize.height) >= 600 else { return .cover }
        return screenSize.width > screenSize.height ? .unfoldedWide : .unfoldedTall
    }

    /// Apple splits its keyboard on the Duo unfolded and held upright (the inner screen wider
    /// than tall); Afterword does too. Apple's Split Keyboard preference can't be read.
    var splitsKeyboard: Bool { self == .unfoldedWide }

    /// How far in from the screen's side Apple's keycaps start on the Duo; nil on an iPhone,
    /// where the keyboard has the whole width.
    var appleKeyInset: CGFloat? {
        switch self {
        case .phone: nil
        // Folded: 18.5 pt in on the 466 pt cover screen, measured beside Apple's keyboard on a
        // Duo (its keycaps start 54.5 px in at 2.95 px per point), so the platter's own inset and
        // the keys' margin add up to it.
        case .cover: 18.5
        // Unfolded: 86 pt in on the 951 pt split screen, 19 pt joined (#3683's screenshots beside
        // Apple's keyboard on a Duo, iOS 27.3: its q starts 18 pt in, a point outside Afterword's).
        case .unfoldedWide: 86
        case .unfoldedTall: 19
        }
    }
}

struct KeyboardMetrics: Equatable, Sendable {
    let side: CGFloat
    let gap: CGFloat
    let rowGap: CGFloat
    let keyHeight: CGFloat
    let stripTop: CGFloat
    let stripHeight: CGFloat
    let stripBottom: CGFloat
    let keysTop: CGFloat
    let keysBottom: CGFloat
    let cornerRadius: CGFloat
    /// How much shorter row 4's keycaps are than the others: where Apple's row 4 reaches
    /// below the bottom of a third-party keyboard's view, Afterword's keeps Apple's top edge.
    var bottomRowTrim: CGFloat = 0
    /// Row 4 on the letter columns, as Apple's is turned and on the Duo folded: the page key,
    /// the globe and emoji on row 1's columns from q (`bottomRowLeadColumn`), space after them,
    /// and return from this many letter pitches in (8, o's column, turned; 8.5, row 2's l
    /// column, on the Duo, where Apple's dictation key sits on m before it). nil: the iPhone's
    /// portrait row.
    var bottomRowReturnColumn: CGFloat?
    /// How many of row 1's columns row 4's first key takes from its edge, where
    /// `bottomRowReturnColumn` places that row: 1.5 on the Duo folded, where Apple's 123 runs
    /// from the edge to a gap before z's column and the globe stands on z; nil, one letter
    /// wide, as it is turned.
    var bottomRowLeadColumn: CGFloat?
    /// Shift and delete (and #+=, 123 on row 3) as a share of a letter's width, where it isn't
    /// the portrait rule (`KeyboardLayout.modifierWidth`): 1.33 turned, as Apple's on every iPhone.
    var modifierLetterRatio: CGFloat?
    /// The strip is Apple's prediction bar (`withAppleBar(turned:)`): as thick as Apple's, its
    /// words on Apple's line and a pending word in Apple's cell-wide bubble.
    var appleBar = false

    /// Apple's keycap corners (iOS 27.2: the same on every iPhone, measured from screenshots
    /// against keys Afterword drew at known radii).
    static let keyCornerRadius: CGFloat = 7.9

    /// iPhone portrait key geometry, as Apple's keyboard draws it beside Afterword in the same field
    /// (iOS 27.2) on an 844 to 874 pt iPhone (17e, 17, 17 Pro): 43 pt keycaps on a 54 pt row
    /// pitch, row 1 on the same line on screen. Apple's row 4 ends 4 pt below where a
    /// third-party keyboard's view ends, so those 4 pt come out of all four rows alike (Ryan's
    /// call after two TestFlight testers found the space bar short, build 126): 42 pt keycaps
    /// with Apple's 11 pt gaps, row 1's top on Apple's, rows 2 to 4 1, 2 and 3 pt above Apple's,
    /// and row 4 ending on the view's bottom edge: 4 × 42 pt + 3 × 11 pt = 201 pt of keys under
    /// the strip. (Row 4 used to keep Apple's top edge and be 4 pt shorter than the others.)
    static let portrait = KeyboardMetrics(
        side: 6.5, gap: 6, rowGap: 11, keyHeight: 42,
        stripTop: 0, stripHeight: stripBarHeight, stripBottom: stripGap,
        keysTop: 0, keysBottom: 0, cornerRadius: keyCornerRadius
    )

    /// Upright on iOS 26 (iPhone 12, 16 and 17 Pro, iOS 26.5, beside Afterword in the same field): the
    /// same keycaps, pitch and prediction bar, but Apple's panel is 7 pt taller under the keys, so
    /// every row is 7 pt higher and row 4 is whole, ending 3 pt above where a third-party
    /// keyboard's view ends: 46 pt + 208 pt of keys (4 × 43 pt + 3 × 11 pt + 3 pt) = 254 pt.
    static let portraitIOS26 = KeyboardMetrics(
        side: 6.5, gap: 6, rowGap: 11, keyHeight: 43,
        stripTop: 0, stripHeight: stripBarHeight, stripBottom: stripGap,
        keysTop: 0, keysBottom: 3, cornerRadius: keyCornerRadius
    )

    /// Whether Apple's iPhone keyboard draws iOS 26's rows (`KeyboardLanguage.systemMajorVersion`):
    /// on iOS 26 (iOS 26.2 to 26.5 simulators, black box) its panel is 7 pt taller under the keys
    /// on an 844 to 874 pt iPhone and 2 pt shorter on a 900 pt or taller one, and turned its keys
    /// are smaller (`landscapeIOS26`). iOS 18 is unmeasured (no simulator runtime) and keeps the
    /// iOS 27 rows Afterword always drew there. The SE, the Duo and the iPad keep one set of metrics.
    static var appleRowsAreIOS26: Bool { KeyboardLanguage.systemMajorVersion == 26 }

    /// Turned, iOS draws no band above the keyboard (iPhone 17 Pro Max, iOS 27.2): Apple's keycaps
    /// start 50 pt below the panel's edge, so the strip is 42 pt and the same gap.
    static let landscapeStripHeight: CGFloat = 42

    /// The other iPhones' key planes (`KeyboardPhoneSize`), measured the same way: a Home-button
    /// iPhone (SE) has 42 pt keycaps on a 54 pt pitch and 4 pt under row 4; one 900 pt or taller
    /// (Air, Pro Max) 45 pt keycaps on a 56 pt pitch and 7 pt under row 4, 5 pt on iOS 26 (Air and
    /// 17 Pro Max, iOS 26.5: every row 2 pt lower, 264 pt in all).
    static func phonePortrait(_ size: KeyboardPhoneSize) -> KeyboardMetrics {
        switch size {
        case .regular:
            return appleRowsAreIOS26 ? .portraitIOS26 : .portrait
        case .homeButton:
            return KeyboardMetrics(
                side: 6.5, gap: 6, rowGap: 12, keyHeight: 42,
                stripTop: 0, stripHeight: stripBarHeight, stripBottom: stripGap,
                keysTop: 0, keysBottom: 4, cornerRadius: keyCornerRadius
            )
        case .large:
            return KeyboardMetrics(
                side: 6.5, gap: 6, rowGap: 11, keyHeight: 45,
                stripTop: 0, stripHeight: stripBarHeight, stripBottom: stripGap,
                keysTop: 0, keysBottom: appleRowsAreIOS26 ? 5 : 7, cornerRadius: keyCornerRadius
            )
        }
    }

    /// Turned, Apple's keys are the same on every iPhone (17e, 17 Pro, Air, 17 Pro Max and SE,
    /// iOS 27.2, beside Afterword in the same field): 32 pt keycaps on a 40 pt pitch, row 4 ending
    /// 2 pt above the bottom of a third-party keyboard's view, 7.9 pt corners, and row 4 on the
    /// letter columns. Under the strip: 50 pt + 154 pt of keys (4 × 32 pt + 3 × 8 pt + 2 pt) =
    /// 204 pt. Afterword drew iOS 26's 27.5 pt keys on a 35.5 pt pitch, 187 pt in all, every row
    /// 2 to 17 pt below Apple's.
    static let landscape = KeyboardMetrics(
        side: 4, gap: 6, rowGap: 8, keyHeight: 32,
        stripTop: 0, stripHeight: landscapeStripHeight, stripBottom: stripGap,
        keysTop: 0, keysBottom: 2, cornerRadius: keyCornerRadius, bottomRowReturnColumn: 8,
        modifierLetterRatio: 1.33
    )

    /// Turned on iOS 26 (iPhone 12, 16, 17 Pro, Air and 17 Pro Max, iOS 26.5): iOS 26's 27.33 pt
    /// keycaps on a 35.33 pt pitch, row 4 ending 4 pt above the view's bottom, in iOS 27's
    /// columns: 50 pt + 137.33 pt of keys (4 × 27.33 pt + 3 × 8 pt + 4 pt) = 187.33 pt, whose top
    /// edge meets Apple's panel edge.
    static let landscapeIOS26 = KeyboardMetrics(
        side: 4, gap: 6, rowGap: 8, keyHeight: 82.0 / 3,
        stripTop: 0, stripHeight: landscapeStripHeight, stripBottom: stripGap,
        keysTop: 0, keysBottom: 4, cornerRadius: keyCornerRadius, bottomRowReturnColumn: 8,
        modifierLetterRatio: 1.33
    )

    /// Turned, a Home-button iPhone (the SE) sets Apple's keys 72 pt in from each side, 47 pt
    /// wide, with 4 pt under row 4; Afterword's ran to 4 pt from the edges, 60.5 pt wide.
    static let homeButtonLandscape: KeyboardMetrics = {
        var m = landscape.with(side: 72)
        m = KeyboardMetrics(
            side: m.side, gap: m.gap, rowGap: m.rowGap, keyHeight: m.keyHeight,
            stripTop: m.stripTop, stripHeight: m.stripHeight, stripBottom: m.stripBottom,
            keysTop: m.keysTop, keysBottom: 4, cornerRadius: m.cornerRadius,
            bottomRowReturnColumn: m.bottomRowReturnColumn, modifierLetterRatio: m.modifierLetterRatio
        )
        return m
    }()

    /// `windowInset` is how far iOS set the keyboard in from each side of the screen (the Duo).
    static func `for`(
        _ orientation: KeyboardOrientation,
        innerWidth: CGFloat? = nil,
        posture: KeyboardPosture = .phone,
        windowInset: CGFloat = 0,
        phoneSize: KeyboardPhoneSize = .regular
    ) -> KeyboardMetrics {
        let base: KeyboardMetrics
        if orientation == .landscape {
            if posture != .phone {
                base = .landscape
            } else if phoneSize == .homeButton {
                base = .homeButtonLandscape
            } else {
                base = appleRowsAreIOS26 ? .landscapeIOS26 : .landscape
            }
        } else if posture == .phone {
            let phone = phonePortrait(phoneSize)
            // Apple's keys start 6.5 pt in on every iPhone from the SE's 375 pt up.
            let side: CGFloat = (innerWidth ?? 402) >= 370 ? 6.5 : 3.0
            base = side == phone.side ? phone : phone.with(side: side)
        } else {
            base = .portrait
        }
        guard posture != .phone else {
            return Self.appleBarIsMeasured ? base.withAppleBar(turned: orientation == .landscape) : base
        }

        // The Duo: Apple's row pitch for each screen (56 pt folded, 63.7 pt unfolded upright,
        // 55.1 pt unfolded and turned), keycaps starting where Apple's do, and no gap under the
        // strip. The unfolded pitches were measured off #3683's screenshots beside Apple's
        // keyboard in the same field (iOS 27.3: rows at 637, 701, 764.7 and 828.3 pt on the
        // 951 pt-tall screen, 49.3 pt keycaps; 441.3, 496.7, 551.7 and 606.7 on the 669 pt-tall
        // one, 41.4 pt keycaps). The 4 pt a row Afterword drew short there left its keys above Apple's
        // and its keyboard 17 pt shorter, the issue's "shorter, and the rows spaced slightly
        // closer together".
        var keyHeight = base.keyHeight
        var rowGap = base.rowGap
        var gap = base.gap
        if orientation == .portrait {
            switch posture {
            case .unfoldedTall:
                keyHeight = 49.6
                rowGap = 14.1
                gap = 9
            case .unfoldedWide:
                keyHeight = 41.7
                rowGap = 13.4
            case .cover:
                keyHeight = 45
                rowGap = 11
            case .phone:
                break
            }
        }
        let side = orientation == .landscape ? base.side : max(0, (posture.appleKeyInset ?? base.side) - windowInset)
        // Measured folded and upright only; unfolded, and folded in landscape, the strip is still
        // Apple's whole bar right on the keys. Folded and upright (iOS 27.2 simulator, beside
        // Apple's keyboard) Apple's row 4 ends 7 pt above the keyboard's bottom and its keycaps
        // round 9.8 pt; Afterword drew 5 pt and 7.9 pt, its rows 2 pt low. Unfolded, Apple's row 4 ends
        // 3.3 pt (upright) and 4 pt (turned) above where iOS ends Afterword's view (#3683's screenshots,
        // iOS 27.3), so the rows land on Apple's rather than a point and a half above them.
        let coverPortrait = posture == .cover && orientation == .portrait
        let keysBottom = coverPortrait
            ? 7
            : orientation == .portrait && posture != .phone
                ? (posture == .unfoldedTall ? 3.3 : 4)
                : orientation == .portrait ? 5 : base.keysBottom
        return KeyboardMetrics(
            side: side, gap: gap, rowGap: rowGap, keyHeight: keyHeight,
            stripTop: base.stripTop,
            stripHeight: coverPortrait ? coverStripHeight : insetStripHeight,
            stripBottom: coverPortrait ? stripGap : 0,
            keysTop: base.keysTop,
            keysBottom: keysBottom,
            cornerRadius: coverPortrait ? 9.8 : base.cornerRadius,
            bottomRowReturnColumn: coverPortrait ? 8.5 : base.bottomRowReturnColumn,
            bottomRowLeadColumn: coverPortrait ? 1.5 : base.bottomRowLeadColumn,
            modifierLetterRatio: base.modifierLetterRatio
        )
    }

    private func with(side: CGFloat) -> KeyboardMetrics { rebuilt(side: side) }

    /// These metrics with a field or two changed and the rest kept.
    func rebuilt(side: CGFloat? = nil, stripHeight: CGFloat? = nil, stripBottom: CGFloat? = nil) -> KeyboardMetrics {
        var m = KeyboardMetrics(
            side: side ?? self.side, gap: gap, rowGap: rowGap, keyHeight: keyHeight,
            stripTop: stripTop, stripHeight: stripHeight ?? self.stripHeight, stripBottom: stripBottom ?? self.stripBottom,
            keysTop: keysTop, keysBottom: keysBottom, cornerRadius: cornerRadius,
            bottomRowTrim: bottomRowTrim, bottomRowReturnColumn: bottomRowReturnColumn,
            bottomRowLeadColumn: bottomRowLeadColumn,
            modifierLetterRatio: modifierLetterRatio
        )
        m.appleBar = appleBar
        return m
    }

    /// These metrics with the keys fitted into a view `height` tall, where iOS gives the keyboard
    /// less than it asked for (TestFlight, Spotlight on an iPhone 17 Pro Max, iOS 27.3: the view
    /// ended about 20 pt short and row 4 fell below it, under iOS's globe band). The strip keeps
    /// its size; the keycaps and the gaps between rows shrink alike.
    /// Unchanged at full height, and while the room for the keys is under half theirs (no
    /// height yet, or a passing one).
    func fitted(toHeight height: CGFloat) -> KeyboardMetrics {
        // Apple's bar gives up its room over the 38 pt strip first, so the keys stay whole.
        if appleBar, height < totalHeight - 0.5, stripHeight > Self.stripBarHeight,
           height - stripArea + stripHeight - Self.stripBarHeight >= keysArea / 2 {
            let give = min(stripHeight - Self.stripBarHeight, totalHeight - height)
            return rebuilt(stripHeight: stripHeight - give).fitted(toHeight: height)
        }
        let keys = height - stripArea
        guard height < totalHeight - 0.5, keys >= keysArea / 2 else { return self }
        let scale = (keys - keysTop - keysBottom + bottomRowTrim) / (4 * keyHeight + 3 * rowGap)
        var fitted = KeyboardMetrics(
            side: side, gap: gap, rowGap: rowGap * scale, keyHeight: keyHeight * scale,
            stripTop: stripTop, stripHeight: stripHeight, stripBottom: stripBottom,
            keysTop: keysTop, keysBottom: keysBottom, cornerRadius: cornerRadius,
            bottomRowTrim: bottomRowTrim, bottomRowReturnColumn: bottomRowReturnColumn,
            bottomRowLeadColumn: bottomRowLeadColumn,
            modifierLetterRatio: modifierLetterRatio
        )
        fitted.appleBar = appleBar
        return fitted
    }

    var stripArea: CGFloat { stripTop + stripHeight + stripBottom }
    /// Row 4's keycap height.
    var bottomRowHeight: CGFloat { keyHeight - bottomRowTrim }
    var keysArea: CGFloat { keysTop + 4 * keyHeight + 3 * rowGap + keysBottom - bottomRowTrim }
    var totalHeight: CGFloat { stripArea + keysArea }
}

/// Pure geometry of the full keyboard: every key's frame and touch target for one width,
/// layer and field kind. Coordinates are in the keyboard view, strip included.
struct KeyboardLayout: Equatable, Sendable {
    /// Shift, delete, #+= and 123 on row 3 (and the Duo's globe and emoji keys) from the letter
    /// pitch: Apple's are 1.227 pitches less 3 pt on every iPhone (45.5 pt on the 17 Pro's
    /// 39.5 pt pitch, 50.2 on the Pro Max's 43.3, 42 on the SE's 36.8; iOS 27.2). A fixed
    /// 1.34 letters was half a point narrow on the 17 Pro.
    static func modifierWidth(letterWidth: CGFloat, gap: CGFloat, metrics: KeyboardMetrics? = nil) -> CGFloat {
        if let ratio = metrics?.modifierLetterRatio { return ratio * letterWidth }
        return 1.227 * (letterWidth + gap) - 3
    }

    /// Row 3's modifier width in this layout (`modifierWidth(letterWidth:gap:)`).
    var modifierWidth: CGFloat { Self.modifierWidth(letterWidth: letterWidth, gap: metrics.gap, metrics: metrics) }
    static let bottomSwitchWidthRatio: CGFloat = 1.56
    static let returnWidthRatio: CGFloat = 2.40
    static let compactReturnWidthRatio: CGFloat = 2.18

    let width: CGFloat
    let orientation: KeyboardOrientation
    let layer: KeyboardLayer
    let field: KeyboardFieldKind
    let showsGlobe: Bool
    let showsEmoji: Bool
    let horizontalInset: CGFloat
    let language: KeyboardLanguage
    let posture: KeyboardPosture
    /// Settings › Labs › Comma and period keys: a comma just left of the space bar and a
    /// period just right of it on the letters page in a text field. True even where the space
    /// bar has no room and they are skipped.
    let commaPeriodKeys: Bool
    let metrics: KeyboardMetrics
    let keys: [KeyboardKey]
    /// The two halves' inner edges while the keyboard is split (the Duo unfolded upright, as
    /// Apple's is there); nil otherwise.
    let split: SplitGeometry?
    init(
        width: CGFloat,
        orientation: KeyboardOrientation = .portrait,
        layer: KeyboardLayer = .letters,
        field: KeyboardFieldKind = .text,
        showsGlobe: Bool = false,
        showsEmoji: Bool = false,
        horizontalInset: CGFloat = 0,
        language: KeyboardLanguage = .english,
        posture: KeyboardPosture = .phone,
        windowInset: CGFloat = 0,
        phoneSize: KeyboardPhoneSize = .regular,
        commaPeriodKeys: Bool = false,
        availableHeight: CGFloat? = nil
    ) {
        self.width = width
        self.orientation = orientation
        self.layer = layer
        self.field = field
        self.showsGlobe = showsGlobe
        self.showsEmoji = showsEmoji
        self.horizontalInset = max(0, horizontalInset)
        self.language = language
        self.posture = posture
        // The letters page in a text field only (not web search, whose `.` is Apple's).
        self.commaPeriodKeys = commaPeriodKeys && layer == .letters && field == .text
        let innerWidth = width - 2 * self.horizontalInset
        var metrics = KeyboardMetrics.for(
            orientation, innerWidth: innerWidth, posture: posture, windowInset: windowInset, phoneSize: phoneSize
        )
        if let availableHeight { metrics = metrics.fitted(toHeight: availableHeight) }
        self.metrics = metrics
        if field.isNumberPad {
            split = nil
            keys = Self.buildNumberPadKeys(
                width: width, metrics: metrics, orientation: orientation, posture: posture, phoneSize: phoneSize,
                decimal: field == .decimalPad, showsGlobe: showsGlobe, inset: self.horizontalInset
            )
        } else if posture.splitsKeyboard, orientation == .portrait {
            let built = Self.buildSplitKeys(
                width: width, metrics: metrics, layer: layer, field: field, showsGlobe: showsGlobe,
                showsEmoji: showsEmoji, inset: self.horizontalInset, commaPeriodKeys: self.commaPeriodKeys
            )
            keys = built.keys
            split = built.split
        } else {
            split = nil
            keys = Self.buildKeys(
                width: width, metrics: metrics, layer: layer, field: field, showsGlobe: showsGlobe,
                showsEmoji: showsEmoji, inset: self.horizontalInset, posture: posture, commaPeriodKeys: self.commaPeriodKeys
            )
        }
    }

    var isSplit: Bool { split != nil }

    /// The Duo folded draws Apple's key labels smaller: its 123 is 70 px wide there against
    /// Afterword's 80 at 2.95 px per point (iOS 27.2), 0.875 of Afterword's upright iPhone size, the same
    /// share Apple's turned keyboard uses. Every other posture draws its labels as they are.
    static let coverLabelScale: CGFloat = 0.875
    var keyLabelScale: CGFloat { posture == .cover && orientation == .portrait ? Self.coverLabelScale : 1 }

    static func height(
        for orientation: KeyboardOrientation,
        posture: KeyboardPosture = .phone,
        phoneSize: KeyboardPhoneSize = .regular
    ) -> CGFloat {
        KeyboardMetrics.for(orientation, posture: posture, phoneSize: phoneSize).totalHeight
    }

    var totalHeight: CGFloat { metrics.totalHeight }

    /// Apple's predictive bar here: the strip with the Dictate key's room (`stripFrame` leaves it out).
    var stripBarFrame: CGRect {
        var full = CGRect(x: horizontalInset, y: metrics.stripTop, width: width - 2 * horizontalInset, height: metrics.stripHeight)
        if let split {
            // Over the right half, where Apple's split keyboard puts its predictions.
            let minX = split.rightEdge - SplitGeometry.stripLead
            full = CGRect(x: minX, y: full.minY, width: full.maxX - minX, height: full.height)
        }
        return full
    }

    /// Where the suggestion / undo strip sits.
    var stripFrame: CGRect {
        let full = stripBarFrame
        guard let dictate = key(.dictate), dictate.row < 0 else { return full }
        let reserved = metrics.appleBar ? KeyboardMetrics.appleIconCellWidth : dictate.frame.width + metrics.side + metrics.gap
        return CGRect(x: full.minX, y: full.minY, width: full.width - reserved, height: full.height)
    }

    /// Where the Full Access hint goes: its two lines and chip keep the strip's band, and on a
    /// split keyboard the empty band over the other half too, so both of its lines read whole
    /// rather than in one half. Its Open Afterword chip stays at the strip's end, beside the Dictate key,
    /// so the band grows away from the key.
    var stripHintBand: CGRect {
        guard isSplit else { return stripFrame }
        return CGRect(x: horizontalInset, y: stripFrame.minY, width: stripFrame.maxX - horizontalInset, height: stripFrame.height)
    }

    /// The column a live dictation reads in (the recording bar's well, ✕ and ✓, and the words
    /// under them), across the keyboard: the keys' own edges, and on a split keyboard a centred
    /// column no wider than `liveColumnWidth`, so the panel reads as one unit instead of
    /// reaching both halves' edges.
    static let liveColumnWidth: CGFloat = 600
    var liveColumn: ClosedRange<CGFloat> {
        let content = max(0, width - 2 * horizontalInset - 2 * metrics.side)
        let column = isSplit ? min(content, Self.liveColumnWidth) : content
        let minX = horizontalInset + metrics.side + (content - column) / 2
        return minX...(minX + column)
    }

    /// The three suggestion slots, in keyboard coordinates: thirds of the bar, as Apple's are
    /// (its dividers sit at a third and two thirds of the keyboard), with the Dictate key's room
    /// taken from the slot beside it. In Apple's bar, thirds of what the Dictate key's cell leaves,
    /// as Apple's three cells share what its icon's cell leaves.
    var stripSlotFrames: [CGRect] {
        let strip = stripFrame
        let bar = metrics.appleBar ? strip : stripBarFrame
        let third = bar.width / 3
        return (0..<3).map { index in
            let minX = max(strip.minX, bar.minX + CGFloat(index) * third)
            let maxX = min(strip.maxX, bar.minX + CGFloat(index + 1) * third)
            return CGRect(x: minX, y: strip.minY, width: max(0, maxX - minX), height: strip.height)
        }
    }

    /// Where the strip sits right on the keys (the Duo), its bottom points, below its pills and
    /// chips, belong to row 1's keys: a tap just above a keycap types it rather than picking a
    /// suggestion.
    static let stripTouchBand: CGFloat = 4

    /// How far above its keycaps row 1 takes touches: the gap under the strip, as Apple's keys
    /// reach about 8 pt above their keycaps to the predictive bar, or `stripTouchBand`.
    var rowOneReach: CGFloat { max(metrics.stripBottom, Self.stripTouchBand) }

    /// Where touches go to the keys: the key area plus `rowOneReach`. Hit frames tile it.
    var touchAreaFrame: CGRect {
        CGRect(x: 0, y: metrics.stripArea - rowOneReach, width: width, height: metrics.keysArea + rowOneReach)
    }

    /// A letter key's width on a 10-key row. Shift, delete and the bottom row are sized
    /// from it in every language, as Apple's are.
    var letterWidth: CGFloat {
        if isSplit { return SplitGeometry.keyWidth }
        return Self.letterWidth(innerWidth: width - 2 * horizontalInset, metrics: metrics)
    }

    /// `x` as it would be with the halves pushed together, so a tap on the right half's G and
    /// one on the left half's land on the same key for Spatial autocorrect.
    func unsplitX(_ x: CGFloat) -> CGFloat {
        guard let split, x >= split.middle else { return x }
        return x - split.shift
    }

    var showsBalloons: Bool { orientation == .portrait }

    func key(_ kind: KeyKind) -> KeyboardKey? {
        keys.first { $0.kind == kind }
    }

    func hitTest(_ point: CGPoint) -> KeyboardKey? {
        keys.first { $0.takes(point) }
    }

    /// The balloon for a character key, kept inside the keyboard's bounds. `nil` for keys
    /// without one (space, modifiers) and in landscape, where there is no room above row 1.
    func balloon(for key: KeyboardKey) -> KeyBalloon? {
        guard showsBalloons, key.character != nil else { return nil }
        let bubbleWidth = key.frame.width + KeyBalloon.extraWidth
        let room = key.frame.minY - KeyBalloon.neck
        let bubbleHeight = room >= KeyBalloon.bubbleHeight ? KeyBalloon.bubbleHeight : max(KeyBalloon.minimumBubbleHeight, room)
        let bubbleY = max(0, key.frame.minY - KeyBalloon.neck - bubbleHeight)
        // An edge key's bubble is pushed in just far enough to stay on screen, as Apple's is.
        let minX = max(0, horizontalInset)
        let maxX = max(minX, width - horizontalInset - bubbleWidth)
        var x = key.frame.midX - bubbleWidth / 2
        x = max(minX, min(maxX, x))
        let bubble = CGRect(
            x: x,
            y: bubbleY,
            width: bubbleWidth,
            height: bubbleHeight
        )
        return KeyBalloon(keyFrame: key.frame, bubble: bubble)
    }

    // MARK: - Building

    static func letterWidth(innerWidth: CGFloat, metrics: KeyboardMetrics) -> CGFloat {
        (innerWidth - 2 * metrics.side - 9 * metrics.gap) / 10
    }

    static func characterRows(for layer: KeyboardLayer) -> [[String]] {
        let punctuation = [".", ",", "?", "!", "'"]
        return switch layer {
        case .letters: KeyboardLanguage.letterRows
        case .numbers: ["1234567890".map(String.init), ["-", "/", ":", ";", "(", ")", "$", "&", "@", "\""], punctuation]
        case .symbols: [
            ["[", "]", "{", "}", "#", "%", "^", "*", "+", "="],
            ["_", "\\", "|", "~", "<", ">", "€", "£", "¥", "•"],
            punctuation,
        ]
        }
    }

    private static func buildKeys(
        width: CGFloat,
        metrics m: KeyboardMetrics,
        layer: KeyboardLayer,
        field: KeyboardFieldKind,
        showsGlobe: Bool,
        showsEmoji: Bool,
        inset: CGFloat,
        posture: KeyboardPosture,
        commaPeriodKeys: Bool
    ) -> [KeyboardKey] {
        let innerWidth = width - 2 * inset
        let rows = characterRows(for: layer)
        let lw = letterWidth(innerWidth: innerWidth, metrics: m)
        let modW = modifierWidth(letterWidth: lw, gap: m.gap, metrics: m)
        let left = inset + m.side
        let right = width - inset - m.side

        func rowY(_ row: Int) -> CGFloat {
            return m.stripArea + m.keysTop + CGFloat(row) * (m.keyHeight + m.rowGap)
        }

        var drawn: [(kind: KeyKind, row: Int, frame: CGRect, label: String)] = []

        func add(_ kind: KeyKind, row: Int, x: CGFloat, w: CGFloat, label: String) {
            let h = row == 3 ? m.bottomRowHeight : m.keyHeight
            drawn.append((kind, row, CGRect(x: x, y: rowY(row), width: w, height: h), label))
        }

        func addCharacters(_ chars: [String], row: Int, startX: CGFloat, keyWidth: CGFloat) {
            var x = startX
            for ch in chars {
                add(.character(ch), row: row, x: x, w: keyWidth, label: ch)
                x += keyWidth + m.gap
            }
        }

        func centredStart(count: Int, keyWidth: CGFloat) -> CGFloat {
            let total = CGFloat(count) * keyWidth + CGFloat(count - 1) * m.gap
            return inset + (innerWidth - total) / 2
        }

        // Rows 1 and 2.
        for row in 0..<2 {
            let chars = rows[row]
            addCharacters(chars, row: row, startX: centredStart(count: chars.count, keyWidth: lw), keyWidth: lw)
        }

        // Row 3: shift (or the symbol-page switch), the middle keys, delete.
        let middle = rows[2]
        switch layer {
        case .letters: add(.shift, row: 2, x: left, w: modW, label: "shift")
        case .numbers: add(.layerSwitch(.symbols), row: 2, x: left, w: modW, label: "#+=")
        case .symbols: add(.layerSwitch(.numbers), row: 2, x: left, w: modW, label: "123")
        }
        if layer == .letters {
            addCharacters(middle, row: 2, startX: centredStart(count: middle.count, keyWidth: lw), keyWidth: lw)
        } else {
            // Apple's punctuation row: five wide keys aligned to the s..k columns between modifiers.
            let edgeGap = 1.5 * (lw + m.gap) - modW
            let count = CGFloat(middle.count)
            let middleW = (innerWidth - 2 * m.side - 2 * modW - 2 * edgeGap - (count - 1) * m.gap) / count
            addCharacters(middle, row: 2, startX: left + modW + edgeGap, keyWidth: middleW)
        }
        add(.delete, row: 2, x: right - modW, w: modW, label: "delete")

        // Row 4: 123/ABC, globe?, emoji?, space, field extras (@ . / . /), Afterword, return.
        // Apple's portrait bottom row stands on row 3's letter columns. On a 40 pt-tall one the
        // emoji key takes only the middle of its keycap, as Apple's does; the Duo unfolded and
        // turned is 41.7 pt tall but keeps its emoji key's whole keycap (`emojiTakesTheMiddle`).
        let emojiTakesTheMiddle = m.keyHeight >= 40 && posture != .unfoldedWide
        let isCompactBottomRow = showsGlobe || showsEmoji || field != .text
        let switchW = isCompactBottomRow ? modW : lw * bottomSwitchWidthRatio
        let returnW = isCompactBottomRow ? (lw * compactReturnWidthRatio) : (lw * returnWidthRatio + m.gap)
        var leading: [(KeyKind, CGFloat, String)] = [
            layer == .letters ? (.layerSwitch(.numbers), switchW, "123") : (.layerSwitch(.letters), switchW, "ABC"),
        ]
        if showsGlobe { leading.append((.globe, modW, "globe")) }
        if showsEmoji { leading.append((.emoji, modW, "emoji")) }
        let trailing = field.keysRightOfSpace(width: lw) + [(.returnKey, returnW, "return")]

        if field == .text, let returnColumn = m.bottomRowReturnColumn {
            // Turned, and on the Duo folded: the page key, the globe and emoji on row 1's
            // columns (`bottomRowLeadColumn`), space up to return's column (on the Duo, Apple's
            // dictation key sits just before return: Afterword has none, so space runs on).
            let pitch = lw + m.gap
            let returnStart = left + returnColumn * pitch
            let leadColumn = m.bottomRowLeadColumn ?? 1
            var lead: [(KeyKind, String)] = [(leading[0].0, leading[0].2)]
            if showsGlobe { lead.append((.globe, "globe")) }
            if showsEmoji { lead.append((.emoji, "emoji")) }
            for (i, (kind, label)) in lead.enumerated() {
                // The first key takes the columns before the rest (one and a half on the Duo
                // folded, where 123 runs to a gap before z); the globe and emoji one each.
                let column = i == 0 ? 0 : leadColumn + CGFloat(i - 1)
                let w = i == 0 && leadColumn != 1 ? leadColumn * pitch - m.gap : lw
                add(kind, row: 3, x: left + column * pitch, w: w, label: label)
            }
            let spaceStart = lead.isEmpty ? left : left + (leadColumn + CGFloat(lead.count - 1)) * pitch
            let spaceEnd = returnStart - m.gap
            add(.space, row: 3, x: spaceStart, w: max(lw, spaceEnd - spaceStart), label: "space")
            add(.returnKey, row: 3, x: returnStart, w: right - returnStart, label: "return")
        } else if field == .text || field == .webSearch && m.bottomRowReturnColumn == nil,
                  emojiTakesTheMiddle {
            // Apple's portrait bottom row stands on row 3's letter columns: 123 (and emoji, or
            // the globe on a Home-button iPhone) share the width from the edge to z's right edge,
            // the space bar runs from x to n, and return from m to the edge. With no emoji key
            // (Emoji not among the keyboards), Apple's 123 takes the whole first block. Afterword's Afterword
            // key, left or right of space, comes out of the space bar. In a web search field
            // Apple's return is 1.75 keys' pitch wide and a `.` one pitch wide stands before it
            // (iPhone 17 Pro, iOS 26.5 and 27.2), so the space bar ends a quarter pitch sooner.
            let pitch = lw + m.gap
            let blockEnd = left + 2.5 * pitch - m.gap
            let returnStart = left + (field == .webSearch ? 8.25 : 7.5) * pitch
            var block: [(KeyKind, String)] = [(leading[0].0, leading[0].2)]
            if showsGlobe { block.append((.globe, "globe")) }
            // Beside the globe, the emoji key takes x's column, where Apple's dictation key is.
            let emojiInColumn = showsEmoji && showsGlobe
            if showsEmoji, !emojiInColumn { block.append((.emoji, "emoji")) }
            var x = left
            if !block.isEmpty {
                let blockW = (blockEnd - left - CGFloat(block.count - 1) * m.gap) / CGFloat(block.count)
                for (kind, label) in block {
                    add(kind, row: 3, x: x, w: blockW, label: label)
                    x += blockW + m.gap
                }
            }
            if emojiInColumn {
                add(.emoji, row: 3, x: x, w: lw, label: "emoji")
                x += lw + m.gap
            }
            var spaceEnd = returnStart - m.gap
            if field == .webSearch {
                spaceEnd -= pitch
                add(.character("."), row: 3, x: spaceEnd + m.gap, w: lw, label: ".")
            }
            add(.space, row: 3, x: x, w: max(lw, spaceEnd - x), label: "space")
            add(.returnKey, row: 3, x: returnStart, w: right - returnStart, label: "return")
        } else {
            let fixed = (leading + trailing).reduce(0) { $0 + $1.1 }
            let itemCount = CGFloat(leading.count + trailing.count + 1)
            let spaceW = max(lw, (right - left) - fixed - (itemCount - 1) * m.gap)
            var x = left
            for (kind, w, label) in leading {
                add(kind, row: 3, x: x, w: w, label: label)
                x += w + m.gap
            }
            add(.space, row: 3, x: x, w: spaceW, label: "space")
            x += spaceW + m.gap
            for (kind, w, label) in trailing {
                add(kind, row: 3, x: x, w: w, label: label)
                x += w + m.gap
            }
        }

        // Settings › Labs › Comma and period keys: a comma just left of the space bar and
        // a period just right of it, taking their width from it, where the bar still holds a
        // letter-wide key and a space besides both.
        if commaPeriodKeys {
            Self.addCommaPeriodKeys(to: &drawn, keyWidth: lw, gap: m.gap)
        }

        // Touch targets: split every gap down the middle; outer keys reach the edges, and row 1
        // the gap under the strip (or the strip's bottom band).
        let top = m.stripArea - max(m.stripBottom, stripTouchBand)
        let bottom = m.totalHeight
        var keys: [KeyboardKey] = []
        // The gap above the space bar is the space bar's, as Apple's (iOS 27.2) is: row 3's keys over it
        // end at their keycaps. Elsewhere gaps split, so a low m over return stays m (Ryan's taps).
        let spaceKeycap = drawn.first { $0.kind == .space && $0.row == 3 }?.frame
        var spaceBand: (CGFloat, CGFloat)?
        for row in 0..<4 {
            let rowKeys = drawn.filter { $0.row == row }.sorted { $0.frame.minX < $1.frame.minX }
            let y0 = row == 0 ? top : rowY(row) - m.rowGap / 2
            let y1 = row == 3 ? bottom : rowY(row + 1) - m.rowGap / 2
            for (i, item) in rowKeys.enumerated() {
                let x0 = i == 0 ? 0 : (rowKeys[i - 1].frame.maxX + item.frame.minX) / 2
                let x1 = i == rowKeys.count - 1 ? width : (item.frame.maxX + rowKeys[i + 1].frame.minX) / 2
                var hit = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
                if row == 3, item.kind == .space, i > 0, rowKeys[i - 1].kind == .emoji {
                    // Apple's emoji key takes only the middle of its keycap, leaving a 9 pt strip
                    // beside the space bar that types nothing. Space takes half of it, keeping a
                    // 4.5 pt dead buffer beside emoji so a thumb aimed at it doesn't type space.
                    let emojiHitMaxX = rowKeys[i - 1].frame.maxX - (emojiTakesTheMiddle ? 6 : 0)
                    if hit.minX - emojiHitMaxX > 4.5 {
                        hit.origin.x -= 4.5
                        hit.size.width += 4.5
                    }
                }
                if row == 2, let space = spaceKeycap, item.frame.midX > space.minX, item.frame.midX < space.maxX {
                    hit.size.height = item.frame.maxY - y0
                    spaceBand = (min(spaceBand?.0 ?? x0, x0), max(spaceBand?.1 ?? x1, x1))
                }
                if item.kind == .emoji, row == 3, emojiTakesTheMiddle {
                    // Apple's emoji key takes taps only well inside its keycap, 6 pt in from each
                    // side and 7.5 pt below its top, and the margins around it type nothing:
                    // a finger aimed at 123 or space that lands near it doesn't switch keyboards.
                    hit = CGRect(x: item.frame.minX + 6, y: item.frame.minY + 7.5, width: item.frame.width - 12, height: y1 - item.frame.minY - 7.5)
                }
                var key = KeyboardKey(kind: item.kind, row: row, frame: item.frame, hitFrame: hit, label: item.label)
                if item.kind == .space, row == 3, let band = spaceBand {
                    key.gapHitFrame = CGRect(x: band.0, y: rowY(3) - m.rowGap, width: band.1 - band.0, height: m.rowGap / 2)
                }
                keys.append(key)
            }
        }
        keys.append(stripDictateKey(width: width, metrics: m, inset: inset))
        return keys
    }
}

/// Where a split keyboard's halves end. Apple's split keyboard on the Duo unfolded upright
/// (iOS 27.2 simulator, 801 pt keyboard): 46.3 pt keycaps on a 57 pt pitch, shift and delete
/// 63.3 pt, 123 66.7 pt, globe and emoji 40.7 pt, return 66 pt; each half starts at the
/// keyboard's side, the middle (about 220 pt) holds no key, and its predictions sit over the
/// right half.
struct SplitGeometry: Equatable, Sendable {
    static let keyWidth: CGFloat = 46.3
    static let gap: CGFloat = 10.7
    static var pitch: CGFloat { keyWidth + gap }
    static let modifierWidth: CGFloat = 63.3
    static let layerSwitchWidth: CGFloat = 66.7
    static let smallKeyWidth: CGFloat = 40.7
    static let returnWidth: CGFloat = 66
    /// How far left of the right half's first key the strip starts (Apple's first prediction).
    static let stripLead: CGFloat = 38.3

    /// The left half's right edge (row 1's last keycap) and the right half's left edge.
    let leftEdge: CGFloat
    let rightEdge: CGFloat

    /// Touches right of this belong to the right half.
    var middle: CGFloat { (leftEdge + rightEdge) / 2 }
    /// How far the right half would move left to sit one gap after the left half.
    var shift: CGFloat { rightEdge - leftEdge - Self.gap }

    /// One row's keys for each half: an even row splits down the middle, an odd one gives its
    /// middle key to both halves, as Apple's English split keeps G and V on both sides.
    static func halves(_ row: [String]) -> (left: [String], right: [String]) {
        let n = row.count
        guard n > 1 else { return (row, row) }
        if n % 2 == 1 {
            return (Array(row[...(n / 2)]), Array(row[(n / 2)...]))
        }
        return (Array(row[..<(n / 2)]), Array(row[(n / 2)...]))
    }
}
