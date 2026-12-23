import QuartzCore
import UIKit
import AfterwordCore

/// Settings › Keyboard › Emoji key and Emoji suggestions in the full keyboard: the emoji key,
/// its panel, the emoji search (the letter keys type into it while the results sit above), and,
/// on their own switch, the strip's emoji for the word typed or just finished ("pizza " offers
/// 🍕). With the key off there is no way into the panel; the suggestions don't need it.
///
/// The index (`EmojiLibrary`, a memory-mapped file and about 0.7 MB of offsets) loads on
/// the first emoji key press or finished word and stays while the keyboard runs, apart
/// from memory warnings; the panel, its grid and the search go when the panel closes.
extension FullKeyboardView {
    var emojiEnabled: Bool {
        emojiOverride ?? true
    }

    var emojiSuggestionsEnabled: Bool {
        emojiOverride ?? true
    }

    /// Emoji in text fields that take any text: not web addresses, email addresses or
    /// ASCII-only fields. The key and the strip's suggestions each follow their own switch.
    func refreshEmojiKey() {
        let document = routedTarget.document
        let takesEmoji: Bool = {
            guard case .keys(let kind, _) = KeyboardFieldRouting.route(for: document.keyboardType), kind.takesWords else { return false }
            return document.keyboardType != .asciiCapable
        }()
        showsEmojiSuggestions = emojiSuggestionsEnabled && takesEmoji
        let shows = emojiEnabled && takesEmoji
        guard engine.showsEmoji != shows else { return }
        engine.showsEmoji = shows
        plane.setNeedsDisplay()
        setNeedsLayout()
    }

    func loadEmojiLibrary() -> EmojiLibrary? {
        let language = engine.language.rawValue
        if let library = emojiLibrary, library.language == language || !EmojiLibrary.languages.contains(language) {
            return library
        }
        emojiLibrary = EmojiLibrary.bundled(language: language, bundle: KeyboardKitResources.bundle)
        return emojiLibrary
    }

    // MARK: - Panel

    func emojiKeyTapped() {
        if routedTarget.isSearching {
            endEmojiSearch()
        } else {
            openEmojiPanel()
        }
    }

    func openEmojiPanel() {
        guard emojiPanel == nil, !showsRecording else { return }
        endTranslationCompose()
        guard let library = loadEmojiLibrary() else { return }
        dismissStyleMenu()
        plane.cancelAllTouches()
        let panel = EmojiPanelView(library: library, usage: currentEmojiUsage)
        panel.palette = palette
        panel.onKeyDown = { [weak self] in self?.keyFeedback() }
        panel.onSelectionStep = { [weak self] in self?.selectionFeedback() }
        panel.onInsert = { [weak self] text, entry, source in self?.insertEmoji(text, entry: entry, source: source) }
        panel.onDelete = { [weak self] in self?.engine.deleteBackward(source: "emoji") }
        panel.onDeleteRepeat = { [weak self] held in self?.engine.repeatDelete(heldFor: held) }
        panel.onLetters = { [weak self] in
            self?.closeEmojiPanel()
        }
        panel.onSearch = { [weak self] in self?.beginEmojiSearch() }
        insertSubview(panel, belowSubview: callout)
        emojiPanel = panel
        for view in [plane, stripView, dictateKey, globeButton] as [UIView] { view.isHidden = true }
        callout.show(nil, label: "")
        accentCallout.isHidden = true
        fillEmojiPanel()
        setNeedsLayout()
        layoutIfNeeded()
    }

    /// The row's suggestions for the text before the cursor and your use, and the grid's
    /// Frequently used.
    func fillEmojiPanel() {
        emojiPanel?.fill(before: engine.typingContext ?? routedTarget.document.documentContextBeforeInput)
    }

    func closeEmojiPanel() {
        guard let panel = emojiPanel else { return }
        if routedTarget.isSearching { endEmojiSearch() }
        panel.tearDown()
        panel.removeFromSuperview()
        emojiPanel = nil
        for view in [plane, stripView, dictateKey] as [UIView] {
            view.isHidden = false
            view.alpha = 1
        }
        engine.textDidChange()
        refreshReturnKey()
        refreshStrip()
        setNeedsLayout()
    }

    func insertEmoji(_ text: String, entry: Int, source: String) {
        // An emoji ends a Hangul run, whether the keys search emoji first or not.
        if routedTarget.isSearching {
            // The keys type into the search; the emoji goes into the field.
            routedTarget.document.insertText(text)
            onTextEdit?()
        } else {
            engine.insertEmoji(text, source: "emoji_\(source)")
        }
        if let library = emojiPanel?.library ?? emojiLibrary, entry < library.entries.count {
            emojiPanel?.usage.record(library.entries[entry].emoji)
        }
    }

    /// An emoji picked from the strip: counted like one from the panel.
    func recordEmojiUse(_ emoji: String) {
        guard let library = emojiLibrary, let entry = library.entryByEmoji[emoji] else { return }
        currentEmojiUsage.record(library.entries[entry].emoji)
    }

    /// A typed or finished word's emoji works in a text field that takes emoji (the emoji key
    /// shows), with autocorrect on and no secure entry, and not one for a password, a one-time
    /// code, a username, an email address or a web address.
    var allowsWordEmoji: Bool {
        let refused: Set<UITextContentType> = [.password, .newPassword, .oneTimeCode, .username, .emailAddress, .URL]
        return engine.target.autocorrectionType != .no && engine.target.isSecureTextEntry != true
            && !(engine.target.textContentType.map(refused.contains) ?? false)
    }

    /// An entry's emoji with your skin tone for it, as the panel and the finished word's chip.
    func emojiText(_ entry: Int, library: EmojiLibrary, usage: EmojiUsageStore) -> String {
        let item = library.entries[entry]
        let tone = item.hasTones ? usage.tone(for: item.emoji) : 0
        return tone > 0 ? item.tones[tone - 1] : item.emoji
    }

    /// Your emoji use as a score per index entry, for ranking shortcode matches.
    func emojiUsageScores(_ usage: EmojiUsageStore, library: EmojiLibrary) -> [Int: Float] {
        var scores: [Int: Float] = [:]
        for (emoji, score) in usage.ranked() {
            if let entry = library.entryByEmoji[emoji] { scores[entry] = score }
        }
        return scores
    }

    // MARK: - Search

    func beginEmojiSearch() {
        guard let panel = emojiPanel, !routedTarget.isSearching else { return }
        routedTarget.query = ""
        panel.isHidden = true

        let field = EmojiSearchField()
        field.palette = palette
        field.onClose = { [weak self] in self?.endEmojiSearch() }
        addSubview(field)
        emojiSearchField = field
        let results = EmojiRowView()
        results.renderer = panel.glyphs
        results.palette = palette
        results.fontSize = panel.rowFontSize
        results.emptyText = String(localized: "No emoji")
        results.onPick = { [weak self] index in
            guard let self, index < self.emojiResultEntries.count, let panel = self.emojiPanel else { return }
            self.keyFeedback()
            let entry = self.emojiResultEntries[index]
            self.insertEmoji(panel.display(for: entry), entry: entry, source: "search")
        }
        addSubview(results)
        emojiResults = results

        plane.isHidden = false
        emojiSearchLift = engine.layout.metrics.stripHeight
        onPreferredHeightChange?()
        engine.configureForField()
        refreshReturnKey()
        refreshEmojiSearch()
        setNeedsLayout()
        layoutIfNeeded()
    }

    /// Typing changed the query: the results follow, your suggestions while it's empty.
    func refreshEmojiSearch() {
        guard let panel = emojiPanel, let query = routedTarget.query else { return }
        emojiSearchField?.query = query
        let library = panel.library
        let ranked = panel.usage.ranked(limit: 32)
        var boost: [Int: Float] = [:]
        for (emoji, score) in ranked {
            if let entry = library.entryByEmoji[emoji] { boost[entry] = score }
        }
        emojiResultEntries = query.trimmingCharacters(in: .whitespaces).isEmpty
            ? panel.suggestions
            : EmojiSuggester.search(query, library: library, usage: boost)
        emojiResults?.setItems(emojiResultEntries.map { (panel.display(for: $0), library.name(of: $0)) })
    }

    func endEmojiSearch() {
        guard routedTarget.isSearching else { return }
        routedTarget.query = nil
        plane.cancelAllTouches()
        emojiSearchField?.removeFromSuperview()
        emojiSearchField = nil
        emojiResults?.removeFromSuperview()
        emojiResults = nil
        emojiResultEntries = []
        emojiSearchLift = 0
        onPreferredHeightChange?()
        engine.configureForField()
        refreshReturnKey()
        if let panel = emojiPanel {
            plane.isHidden = true
            panel.isHidden = false
            fillEmojiPanel()
        }
        setNeedsLayout()
    }

    func layoutEmoji(content: CGRect, lift: CGFloat) {
        let layout = engine.layout
        let m = layout.metrics
        if let panel = emojiPanel {
            panel.frame = routedTarget.isSearching ? content : bounds
            panel.metrics = m
            panel.horizontalInset = layout.horizontalInset
        }
        let inset = layout.horizontalInset
        // Centred on the strip's words' line, as the emoji panel's top row.
        let band = m.stripLineBand
        emojiSearchField?.frame = CGRect(x: inset, y: m.stripTop + lift + band.top, width: bounds.width - 2 * inset, height: band.height)
        emojiResults?.frame = CGRect(x: inset + m.side, y: 0, width: bounds.width - 2 * (inset + m.side), height: lift)
    }

    // MARK: - Strip

    /// Up to three emoji for the word just finished, when the strip would be empty.
    func emojiForFinishedWord() -> [KeyboardSuggestion] {
        guard showsEmojiSuggestions, emojiPanel == nil, !routedTarget.isSearching,
              engine.target.autocorrectionType != .no else { return [] }
        let before = engine.typingContext ?? routedTarget.document.documentContextBeforeInput
        guard let before, before.hasSuffix(" "), !before.hasSuffix("  ") else { return [] }
        guard let library = loadEmojiLibrary() else { return [] }
        let usage = currentEmojiUsage
        return EmojiSuggester.forFinishedWord(before, library: library).map { entry in
            let item = library.entries[entry]
            let tone = item.hasTones ? usage.tone(for: item.emoji) : 0
            let emoji = tone > 0 ? item.tones[tone - 1] : item.emoji
            return KeyboardSuggestion(displayText: emoji, replacement: emoji, kind: .emoji)
        }
    }

    /// The strip's suggestions with its emoji (`refreshStrip`): in an
    /// empty strip or one of next words, the finished word's, unless `quiet` (Undo, a status or
    /// a clipboard chip has the strip, and the next words go too); else the typed word's.
    func withStripEmoji(_ suggestions: [KeyboardSuggestion], quiet: Bool) -> [KeyboardSuggestion] {
        guard suggestions.isEmpty || suggestions.first?.kind == .nextWord else {
            return withTypedWordEmoji(suggestions) ?? suggestions
        }
        guard !quiet else { return [] }
        let emoji = emojiForFinishedWord()
        guard !emoji.isEmpty else { return suggestions }
        // The finished word's emoji, with next words beside it so every slot fills: one emoji
        // takes the centre.
        let words = Array(suggestions.prefix(max(0, 3 - emoji.count)))
        return emoji.count == 1 && words.count == 2 ? [words[0], emoji[0], words[1]] : emoji + words
    }

    /// The strip while a word that names an emoji is typed ("smile" offers 😊, as Apple's
    /// keyboard does): its emoji in the next empty slot, else in place of the right slot's
    /// runner-up word, else the centre's; never in place of what you typed, a revert, the
    /// word space will put in, or your own words, and never while space would put in another
    /// word. Whole words only, as the finished word's emoji (`EmojiSuggester.forWord`), in a
    /// field that takes them (`allowsWordEmoji`), not for a swiped word (the strip
    /// shows its readings). Nil leaves the strip as it is. A tap puts the emoji in the word's
    /// place (`FullKeyboardEngine.acceptEmoji`).
    func withTypedWordEmoji(_ suggestions: [KeyboardSuggestion]) -> [KeyboardSuggestion]? {
        guard showsEmojiSuggestions, emojiPanel == nil, !routedTarget.isSearching, allowsWordEmoji,
              !suggestions.contains(where: { $0.kind == .swiped }),
              let token = AutocorrectEngine.currentToken(in: engine.typingContext ?? engine.textBefore),
              token.count >= 2, token.allSatisfy(\.isLetter),
              !(engine.target.documentContextAfterInput?.first.map { $0.isLetter || $0.isNumber } ?? false),
              !suggestions.contains(where: { $0.willAutoReplace && $0.replacement.caseInsensitiveCompare(token) != .orderedSame }),
              let library = loadEmojiLibrary(),
              let entry = EmojiSuggester.forWord(EmojiText.fold(token), library: library, limit: 1).first else { return nil }
        let emoji = emojiText(entry, library: library, usage: currentEmojiUsage)
        let chip = KeyboardSuggestion(displayText: emoji, replacement: emoji, kind: .emoji)
        var strip = suggestions
        if strip.count < 3 { return strip + [chip] }
        let autocorrect = engine.autocorrect
        func keeps(_ item: KeyboardSuggestion) -> Bool {
            item.kind == .keepLiteral || item.kind == .revert || item.willAutoReplace
                || autocorrect.isVocabularySpelling(item.replacement) || autocorrect.isOwnSpelling(item.replacement)
                || autocorrect.vocabularyCompletion(for: token) == item.replacement
        }
        guard let slot = [2, 1].first(where: { !keeps(strip[$0]) }) else { return nil }
        strip[slot] = chip
        return strip
    }
}
