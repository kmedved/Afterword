import AfterwordCore
import Foundation

/// Where a finished dictation goes once it's back: a warm-session `KeyboardResult`, or an
/// in-keyboard dictation the keyboard couldn't type (`KeyboardHeldDictation`). It types itself in
/// only while the keyboard shows in the field it started in; anywhere else it's offered as Paste
/// dictation in the strip.
///
/// An offer stays on every poll until it's pasted (exactly once, `paste`), dismissed (`dismiss`),
/// claimed by another keyboard, or expires. A later poll never consumes it: a result of this
/// keyboard's own job offered because the field changed is remembered (`offeredResultIDs`) and
/// offered again, and only a job this keyboard cancelled has its result consumed unseen.
@MainActor
public final class KeyboardDictationDelivery {
    public struct Offer: Equatable, Sendable {
        public let id: String
        public let text: String
        /// A held in-keyboard dictation (else a warm-session result).
        public let held: Bool
        public let style: DictationStyle?
        /// Said in the Private section: offered only while it's open.
        public private(set) var isPrivate = false
        private(set) var recordedAt: TimeInterval?
        #if !AFTERWORD_DISTRIBUTION
        public private(set) var pipelineDiagnostic: RecentDictationDiagnostic?
        #endif

        public init(id: String, text: String, held: Bool, style: DictationStyle?) {
            self.id = id
            self.text = text
            self.held = held
            self.style = style
        }

        init(_ result: KeyboardResult) {
            self.init(id: result.id, text: result.text, held: false, style: result.style)
            (isPrivate, recordedAt) = (result.isPrivate == true, result.recordedAt)
            #if !AFTERWORD_DISTRIBUTION
            self.pipelineDiagnostic = result.recentDictationDiagnostic
            #endif
        }

        init(_ held: KeyboardHeldDictation) {
            self.init(id: held.id, text: held.text, held: true, style: held.style)
            (isPrivate, recordedAt) = (held.isPrivate == true, held.recordedAt)
            #if !AFTERWORD_DISTRIBUTION
            self.pipelineDiagnostic = held.recentDictationDiagnostic
            #endif
        }
    }

    /// The keyboard's side of one poll.
    public struct Context: Sendable {
        public var isShown: Bool
        public var currentDocument: UUID?
        /// This keyboard's warm-session job, and the field it started in.
        public var warmJobID: String?
        public var warmJobDocument: UUID?
        /// A dictation handed to Afterword by opening it, and its field.
        public var handoffJobID: String?
        public var handoffDocument: UUID?

        public init(
            isShown: Bool,
            currentDocument: UUID?,
            warmJobID: String? = nil,
            warmJobDocument: UUID? = nil,
            handoffJobID: String? = nil,
            handoffDocument: UUID? = nil
        ) {
            self.isShown = isShown
            self.currentDocument = currentDocument
            self.warmJobID = warmJobID
            self.warmJobDocument = warmJobDocument
            self.handoffJobID = handoffJobID
            self.handoffDocument = handoffDocument
        }
    }

    /// What a poll did that the keyboard acts on.
    public struct Report: Equatable, Sendable {
        /// This keyboard's job whose result came back (the keyboard settles it).
        public var finishedJobID: String?
        /// That job was the handoff (the keyboard forgets it).
        public var finishedHandoff = false
        /// That job's result went in by itself, as this poll's first `insert`.
        public var finishedJobInserted = false
        /// Results and held dictations that went in by themselves.
        public var insertedIDs: [String] = []
        #if !AFTERWORD_DISTRIBUTION
        public fileprivate(set) var insertedDiagnostics: [String: RecentDictationDiagnostic] = [:]
        /// What the hub has of that job's dictation.
        public fileprivate(set) var finishedJobHubDictation: HubHeardDictation?
        /// The warm-session job whose result is offered as Paste dictation: this keyboard's as it's
        /// first offered, another keyboard's on every poll.
        public fileprivate(set) var offeredJobID: String?

        fileprivate mutating func noteInsertion(_ id: String, diagnostic: RecentDictationDiagnostic?) {
            guard var diagnostic else { return }
            diagnostic.didInsert()
            insertedDiagnostics[id] = diagnostic
        }
        #endif
        /// Optional strip notice from the warm session when cloud cleanup failed or is paused.
        public var finishedJobCleanupNotice: KeyboardFallbackNotice?
        /// A Voice Edit Mode rewrite returned after the host selection changed or disappeared.
        public var finishedJobEditSelectionChanged = false

        public init() {}
    }

    /// What the strip offers as Paste dictation now.
    public private(set) var offer: Offer?
    /// Jobs this keyboard cancelled: their results are consumed without going in.
    private var cancelledJobIDs: Set<String> = []
    /// Results of this keyboard's own jobs it offered instead of typing: offered on every poll
    /// after, never typed by themselves later and never taken for a cancelled job's.
    private var offeredResultIDs: Set<String> = []

    public init() {}

    /// The job was cancelled here: its result, if one still comes, never goes in.
    public func cancel(jobID: String) {
        cancelledJobIDs.insert(jobID)
    }

    /// Reads the bridge's newest result and held dictation: types in what belongs in this field
    /// (`insert`), applies Voice Edit Mode replacements while the original selection still matches
    /// (`insertEdit`), and keeps the rest offered (`offer`).
    @discardableResult
    public func poll(
        bridge: KeyboardBridge,
        context: Context,
        at now: TimeInterval = Date().timeIntervalSince1970,
        insert: (String, DictationStyle?) -> Void,
        insertEdit: ((String, String) -> Bool)? = nil
    ) -> Report {
        var report = Report()
        var next: Offer?
        if let result = bridge.pendingResult(at: now) {
            if cancelledJobIDs.contains(result.jobID) {
                // Cancelled here: consumed quietly, without going in.
                bridge.claimResult(result.id)
            } else if offeredResultIDs.contains(result.id) {
                // Offered on an earlier poll: it stays offered until Paste, ✕, or it expires.
                next = Offer(result)
            } else {
                let isHandoff = context.handoffJobID == result.jobID
                let isWarmJob = context.warmJobID == result.jobID
                if isHandoff || isWarmJob {
                    report.finishedJobID = result.jobID
                    report.finishedHandoff = isHandoff
                    if let title = result.cleanupNoticeTitle, let detail = result.cleanupNoticeDetail {
                        report.finishedJobCleanupNotice = KeyboardFallbackNotice(title: title, detail: detail)
                    }
                    let started = (isHandoff ? context.handoffDocument : nil)
                        ?? (isWarmJob ? context.warmJobDocument : nil)
                        ?? result.document
                    if let replaced = result.replacedSelection, !replaced.isEmpty {
                        if bridge.claimResult(result.id) {
                            let canApply = KeyboardDocument.autoInserts(
                                isShown: context.isShown, started: started, current: context.currentDocument
                            )
                            if canApply, insertEdit?(result.text, replaced) == true {
                                report.insertedIDs.append(result.id)
                                #if !AFTERWORD_DISTRIBUTION
                                report.noteInsertion(result.id, diagnostic: result.recentDictationDiagnostic)
                                report.finishedJobHubDictation = result.hubDictation
                                #endif
                                report.finishedJobInserted = true
                            } else {
                                report.finishedJobEditSelectionChanged = true
                            }
                        }
                    } else if KeyboardDocument.autoInserts(isShown: context.isShown, started: started, current: context.currentDocument) {
                        // Exactly one keyboard wins the claim; another one already typed it otherwise.
                        if bridge.claimResult(result.id) {
                            insert(result.text, result.style)
                            report.insertedIDs.append(result.id)
                            #if !AFTERWORD_DISTRIBUTION
                            report.noteInsertion(result.id, diagnostic: result.recentDictationDiagnostic)
                            report.finishedJobHubDictation = result.hubDictation
                            #endif
                            report.finishedJobInserted = true
                        }
                    } else {
                        offeredResultIDs.insert(result.id)
                        next = Offer(result)
                        #if !AFTERWORD_DISTRIBUTION
                        report.offeredJobID = result.jobID
                        #endif
                    }
                } else if result.replacedSelection != nil {
                    // A rewrite belongs only to the selection its own keyboard captured.
                    bridge.claimResult(result.id)
                } else {
                    // Another keyboard's job, or one this keyboard never saw start: offered.
                    next = Offer(result)
                    #if !AFTERWORD_DISTRIBUTION
                    report.offeredJobID = result.jobID
                    #endif
                }
            }
        }
        if let held = bridge.heldDictation {
            switch held.delivery(in: context.currentDocument, at: now) {
            case .insert where context.isShown:
                // By id: a newer held dictation written since it was read stays. Typed only once
                // it's gone from disk, so no other keyboard can type it too (one that can't be
                // cleared now is tried again at the next poll).
                if bridge.clearHeldDictation(id: held.id) {
                    insert(held.text, held.style)
                    report.insertedIDs.append(held.id)
                    #if !AFTERWORD_DISTRIBUTION
                    report.noteInsertion(held.id, diagnostic: held.recentDictationDiagnostic)
                    #endif
                }
            case .insert, .offer:
                if next == nil { next = Offer(held) }
            case .expired:
                bridge.clearHeldDictation(id: held.id)
            }
        }
        offer = next
        return report
    }

    /// Paste dictation: the offer goes in once and is gone. False when there's nothing to paste
    /// or another keyboard already took it, or it's private and the Private section closed since the last poll.
    @discardableResult
    public func paste(bridge: KeyboardBridge, insert: (String, DictationStyle?) -> Void) -> Bool {
        guard let offer else { return false }
        self.offer = nil
        offeredResultIDs.remove(offer.id)
        guard bridge.mayPass(isPrivate: offer.isPrivate, recordedAt: offer.recordedAt) else { return false }
        if offer.held {
            switch bridge.heldDictation?.id {
            case offer.id?:
                // Not cleared (another keyboard took it, or the file can't be removed): not typed
                // here, so it can't go in twice.
                guard bridge.clearHeldDictation(id: offer.id) else { return false }
            case nil:
                // Another keyboard typed it already.
                return false
            case _?:
                // A newer held dictation took its place on disk: this one still goes in from
                // the offer (it would be lost otherwise), and the newer one stays held.
                break
            }
        } else if !bridge.claimResult(offer.id) {
            return false
        }
        insert(offer.text, offer.style)
        return true
    }

    /// The offer's ✕: the dictation is dropped for good (no keyboard offers it again).
    public func dismiss(bridge: KeyboardBridge) {
        guard let offer else { return }
        self.offer = nil
        offeredResultIDs.remove(offer.id)
        if offer.held {
            bridge.clearHeldDictation(id: offer.id)
        } else {
            bridge.claimResult(offer.id)
        }
    }
}
