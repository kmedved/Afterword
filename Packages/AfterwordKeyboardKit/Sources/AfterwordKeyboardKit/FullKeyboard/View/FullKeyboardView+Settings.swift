import UIKit

/// The keyboard's settings (Settings › Keyboard and its Labs), applied on every sync.
@MainActor
extension FullKeyboardView {
    /// Settings › Labs › Comma and period keys. No row changes height, so the host is asked for
    /// nothing.
    func syncCommaPeriodKeys() {
        let on = FullKeyboardSettings().commaPeriodKeys
        guard engine.commaPeriodKeys != on else { return }
        plane.cancelAllTouches()
        dismissStyleMenu()
        engine.commaPeriodKeys = on
        setNeedsLayout()
    }

    /// Smart context autocorrect: while its switch is on, on an iPhone that runs it, the keys
    /// read the neural typing model (which answers only once the keyboard has loaded it:
    /// `KeyboardNeuralLM`). Off, they type without it and the model is let go.
    func syncSmartContext(_ settings: FullKeyboardSettings) {
        let model: KeyboardNeuralLM? = settings.smartContextAutocorrect && TypingLMHardwareGate.isEligible() ? .shared : nil
        guard engine.autocorrect.typingLM !== model else { return }
        engine.autocorrect.typingLM = model
        if model == nil { KeyboardNeuralLM.shared.unload() }
        engine.refreshSuggestions()
    }

    func syncSettings() {
        let settings = FullKeyboardSettings()
        engine.performBatchUpdates {
            let journal = TypingJournal.sharedIfEnabled()
            if engine.journal !== journal { engine.journal = journal }
            syncDiagnosticLogging()
            let adaptive = AdaptiveTouch.sharedIfEnabled(persistent: hostController?.hasFullAccess == true)
            if engine.adaptiveTouch !== adaptive { engine.adaptiveTouch = adaptive }
            engine.adaptiveHitTest = true
            syncSmartContext(settings)
        }
        syncTypingSwitches(settings)
    }

    /// The switches that only change how the keys type, and the models behind them.
    func syncTypingSwitches(_ settings: FullKeyboardSettings) {
        engine.performBatchUpdates {
            engine.autoCapitalizes = settings.autoCapitalization
            stripView.pullUndoEnabled = settings.pullDownToUndoAutocorrect
            engine.periodPunctuation = settings.periodPunctuation
            engine.holdSpaceDictates = settings.holdSpaceDictates
            syncCommaPeriodKeys()
            refreshEmojiKey()
            let vocabulary = KeyboardKitPreferences.current.vocabulary.cleanedTerms
            if engine.autocorrect.isEnabled != settings.autocorrect || engine.autocorrect.vocabulary != vocabulary {
                engine.autocorrect.isEnabled = settings.autocorrect
                engine.autocorrect.setVocabulary(vocabulary)
                engine.refreshSuggestions()
            }
        }
        syncSpatialAutocorrect()
        syncSwipeTyping()
    }

    func syncSwipeTyping() {
        let model = FullKeyboardSettings().swipeTyping && !UIAccessibility.isVoiceOverRunning ? TypingDecoderModel.bundled : nil
        if plane.swipe?.model !== model {
            plane.swipe = model.map { SwipeTyping(engine: engine, model: $0) }
        } else {
            plane.swipe?.syncWords()
        }
    }

    func syncDiagnosticLogging() {
        let allowed = KeyboardDiagnosticCapture.allowsTypingCapture(field: engine.field, target: engine.target)
        // The keys clear `typingLog` before setting up another field, so nil here is a new field.
        let desired = TypingLogger.shared.configured(
            forAllowedField: allowed, target: engine.target, field: engine.field, newField: engine.typingLog == nil
        )
        if engine.typingLog !== desired {
            engine.typingLog = desired
            if desired != nil {
                engine.logState("field")
            }
        }
    }

    func syncSpatialAutocorrect() {
        engine.performBatchUpdates {
            let model = TypingDecoderModel.bundled
            if engine.letterOdds !== model {
                engine.letterOdds = model
                engine.refreshSuggestions()
            }
            if engine.autocorrect.decoder?.model !== model {
                engine.autocorrect.decoder = model.map { TypingDecoder(model: $0) }
                engine.refreshSuggestions()
            }
            let key = TapOffsetsKey(
                journalID: engine.journal.map(ObjectIdentifier.init),
                keysRevision: engine.journal?.keysRevision ?? 0,
                layoutRevision: engine.layoutRevision
            )
            guard key != lastTapOffsetsKey else { return }
            lastTapOffsetsKey = key
            engine.tapOffsets = TypingDecoder.offsets(from: engine.journal?.currentKeys ?? [:], layout: engine.layout)
        }
    }
}
