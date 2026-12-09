import Foundation

/// The in-keyboard capture page's PCM queue (`KeyboardWebCapture`), as JavaScript the page embeds.
///
/// The page posts at most `maxUnackedChunks` chunks the keyboard hasn't acknowledged, so a busy
/// keyboard never piles audio up in its own memory; the rest wait in the page's own process. At
/// Stop they all go before "stopped", still at the keyboard's pace (`drain`). Nothing is dropped
/// unless more than `maxPendingChunks` wait at once (about 90 s of audio the keyboard never
/// acknowledged), and then each drop is counted and reported with "stopped" (`dropped`), so the
/// keyboard marks the capture incomplete instead of reporting a clean one.
public enum KeyboardCaptureChunkQueue {
    /// Chunks posted but not yet acknowledged.
    public static let maxUnackedChunks = 16
    /// Chunks waiting in the page for room: 1,024 of 4,096 samples is about 87 s at 48 kHz (about
    /// 11 MB as base64, in the web view's own process).
    public static let maxPendingChunks = 1024

    /// `makeAfterwordChunkQueue(post, maxUnacked, maxPending)`: `push(chunk)`, `ack()`, `drain(done)`
    /// (calls `done` once nothing waits; several may wait), `flushAll()` (posts everything left at once, for a
    /// keyboard that stopped acknowledging), `reset()`, `dropped()`, `pendingCount()`, `unackedCount()`.
    /// No timers, so it runs the same in a test's JavaScript context.
    public static let script = """
    function makeAfterwordChunkQueue(post, maxUnacked, maxPending) {
      let unacked = 0, pending = [], dropped = 0, waiters = [];
      function settle() {
        if (!waiters.length || pending.length) return;
        const done = waiters;
        waiters = [];
        done.forEach((f) => f());
      }
      function pump() {
        while (pending.length && unacked < maxUnacked) { unacked++; post(pending.shift()); }
        settle();
      }
      return {
        reset() { unacked = 0; pending = []; dropped = 0; settle(); },
        push(chunk) {
          pending.push(chunk);
          while (pending.length > maxPending) { pending.shift(); dropped++; }
          pump();
        },
        ack() { unacked = Math.max(0, unacked - 1); pump(); },
        drain(done) { waiters.push(done); pump(); },
        flushAll() { while (pending.length) { unacked++; post(pending.shift()); } settle(); },
        dropped() { return dropped; },
        pendingCount() { return pending.length; },
        unackedCount() { return unacked; },
      };
    }
    """
}

/// The keyboard's tally of one capture's numbered PCM chunks (`seq`, from 1): whether every chunk
/// the page made reached the WAV. A gap in the numbers, chunks missing after the last one received
/// (the page's "stopped" names its last), or chunks the page itself dropped over its cap all count
/// as `droppedChunks`; a capture is complete only once "stopped" arrived and none were lost.
public struct KeyboardCaptureChunkLedger: Equatable, Sendable {
    public private(set) var received = 0
    public private(set) var highestSequence = 0
    /// Numbers skipped between chunks received.
    public private(set) var skipped = 0
    /// Chunks that arrived again, or out of order behind a later one (never written twice).
    public private(set) var duplicates = 0
    /// The last chunk the page made, from its "stopped".
    public private(set) var finalSequence: Int?
    /// Chunks the page dropped over its cap, from its "stopped".
    public private(set) var pageDropped = 0

    public init() {}

    /// The page started a new capture: its numbers start over at 1 (losses so far stay counted).
    public mutating func restart() {
        highestSequence = 0
        finalSequence = nil
    }

    /// A chunk arrived. Returns whether to write it (false for one already written).
    public mutating func accept(sequence: Int?) -> Bool {
        guard let sequence else {
            received += 1
            return true
        }
        guard sequence > highestSequence else {
            duplicates += 1
            return false
        }
        skipped += sequence - highestSequence - 1
        highestSequence = sequence
        received += 1
        return true
    }

    /// The page's "stopped": the last chunk it made, and how many it dropped.
    public mutating func stopped(lastSequence: Int?, dropped: Int?) {
        finalSequence = lastSequence ?? highestSequence
        pageDropped += max(0, dropped ?? 0)
    }

    /// Chunks made after the last one received.
    public var missingTail: Int {
        finalSequence.map { max(0, $0 - highestSequence) } ?? 0
    }

    /// Chunks lost, counted once whether the page's tally or the gaps saw them.
    public var droppedChunks: Int {
        max(skipped + missingTail, pageDropped)
    }

    /// The page confirmed its end ("stopped").
    public var stopConfirmed: Bool { finalSequence != nil }

    public var isComplete: Bool { stopConfirmed && droppedChunks == 0 }
}
