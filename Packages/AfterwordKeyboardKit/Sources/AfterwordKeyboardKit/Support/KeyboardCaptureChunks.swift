import Foundation

/// The in-keyboard capture page's PCM queue (`KeyboardWebCapture`), as JavaScript the page embeds.
///
/// The page posts at most `maxUnackedChunks` chunks the keyboard hasn't acknowledged, so a busy
/// keyboard never piles audio up in its own memory; the rest wait in the page's own process. At
/// Stop they all go before "stopped", still at the keyboard's pace (`drain`). Nothing is dropped
/// unless the pending sample budget is full (about 90 s at 48 kHz). Each drop is
/// counted and reported with "stopped" (`dropped`), so the
/// keyboard marks the capture incomplete instead of reporting a clean one.
public enum KeyboardCaptureChunkQueue {
    /// Chunks posted but not yet acknowledged.
    public static let maxUnackedChunks = 16
    /// Page budget in units of 4,096 samples. The page scales it for smaller buffers (about 87 s at 48 kHz,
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

/// What an interruption cost a capture, measured where the audio is made: the page's processor
/// (`KeyboardWebCapture`) hands every buffer to this meter, and "stopped" reports its totals.
///
/// - `zeroSeconds`: exact-zero samples (as written to the WAV) in runs of 100 ms or more, counted
///   across buffer boundaries, between sounds: a muted microphone gives full buffers of zeros. A
///   run before the first sound (the microphone opening) or still open at Stop isn't counted, as
///   the hub's clip-health check counts silence only inside a clip.
/// - `missingSeconds`: capture time that never became a buffer, estimated from the clock: a
///   suspended context stops calling the processor, and a closed one being rebuilt has none. Each
///   buffer's lateness (when it came, less the audio before it) stays level while nothing is
///   lost, whatever the callbacks' jitter (a late one and those that catch up after it come back
///   to it); every stretch with no buffer raises it for good. Missing is the final lateness over
///   the least: the last buffer's when it rose more than a buffer (a stretch with no buffer, not
///   a late callback), otherwise the lesser of the last two; lowered by the buffer flushed after
///   Stop if it came on time (the callbacks caught up), never raised by it. Plus a stretch with
///   no buffer still open at Stop (more than two buffers, less one). No time counts before the
///   first buffer (setup) or after Stop (`end`: the flush and the drain); the flushed buffer's
///   samples still count toward the zeros.
/// - `missingAtStopSeconds`: the part of `missingSeconds` still open at Stop (no buffer came again
///   before it): audio that stopped coming before the end, often after the speaker had finished.
///   The rest of `missingSeconds` was mid-clip (buffers came after it).
///
/// The two never overlap: zeros are samples written, missing time is time with none.
public enum KeyboardCaptureLossMeter {
    /// The shortest run of exact zeros that counts (a live microphone never gives one).
    public static let minimumZeroRun: Double = 0.1
    /// A capture that lost this much (zeros or missing) is incomplete, and the strip says so.
    public static let lossThreshold: Double = 0.1

    /// `makeAfterwordLossMeter(rate, bufferSize)`: `buffer(pcm, now)` (an `Int16Array` handed over
    /// at `now`, in milliseconds), `end(now)`, `result()`
    /// (`{ zeroSeconds, missingSeconds, missingAtStopSeconds }`). No timers, so it runs the same in a
    /// test's JavaScript context.
    public static let script = """
    function makeAfterwordLossMeter(rate, bufferSize) {
      const minRun = Math.max(1, Math.round(rate * \(minimumZeroRun)));
      const bufferMs = bufferSize / rate * 1000;
      const stallFrames = Math.ceil(rate * 0.300);
      let zeroRun = 0, heard = false, zeros = 0;
      let frames = 0, earliest = null, latest = null, previous = null, afterStop = null, lastAt = null, tailMs = 0, ended = false;
      return {
        // A Bluetooth track can claim to be live throughout a long run of digital zeros.
        // Never reopen for microphone startup, quiet nonzero samples or the final flush.
        stalled() { return heard && !ended && zeroRun >= stallFrames; },
        buffer(pcm, now) {
          for (let i = 0; i < pcm.length; i++) {
            if (pcm[i] === 0) { zeroRun++; continue; }
            if (zeroRun) { if (heard && zeroRun >= minRun) zeros += zeroRun; zeroRun = 0; }
            heard = true;
          }
          const lateness = now - frames / rate * 1000;
          frames += pcm.length;
          if (ended) { afterStop = afterStop === null ? lateness : Math.min(afterStop, lateness); return; }
          earliest = earliest === null ? lateness : Math.min(earliest, lateness);
          previous = latest;
          latest = lateness;
          lastAt = now;
        },
        end(now) {
          if (ended) return;
          ended = true;
          if (lastAt !== null && now - lastAt > 2 * bufferMs) tailMs = now - lastAt - bufferMs;
        },
        result() {
          let settled = previous === null || latest - previous > bufferMs ? latest : Math.min(previous, latest);
          if (settled !== null && afterStop !== null) settled = Math.min(settled, afterStop);
          const insideMs = settled === null ? 0 : Math.max(0, settled - earliest);
          return { zeroSeconds: zeros / rate, missingSeconds: (insideMs + tailMs) / 1000, missingAtStopSeconds: tailMs / 1000 };
        },
      };
    }
    """
}

/// The keyboard's tally of one capture's numbered PCM chunks (`seq`, from 1): whether every chunk
/// the page made reached the WAV. A gap in the numbers, chunks missing after the last one received
/// (the page's "stopped" names its last), or chunks the page itself dropped over its cap all count
/// as `droppedChunks`. Audio an interruption took (`KeyboardCaptureLossMeter`) counts too: a capture
/// is complete only once "stopped" arrived, no chunk was lost, and less than 100 ms went to zeros
/// or never arrived.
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
    /// Exact zeros inside the capture and capture time that never arrived, as the page measured
    /// them (`KeyboardCaptureLossMeter`), from its "stopped".
    public private(set) var pageZeroSeconds: Double?
    public private(set) var pageMissingSeconds: Double?
    /// The part of `pageMissingSeconds` still open at the last "stopped" (the capture's end); an
    /// earlier capture's, before a restart, was mid-clip.
    public private(set) var pageMissingAtStopSeconds: Double?
    /// When "stopped" never comes: chunks that were all exact zeros (a live microphone never gives
    /// a full buffer of them), between chunks with sound.
    public private(set) var silentChunkSeconds: Double = 0
    private var heardSound = false
    private var openSilentSeconds: Double = 0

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

    /// A chunk was written: `peak` its loudest sample (0 for all exact zeros), `seconds` its length.
    public mutating func written(peak: Float, seconds: Double) {
        guard peak > 0 else {
            openSilentSeconds += max(0, seconds)
            return
        }
        if heardSound { silentChunkSeconds += openSilentSeconds }
        openSilentSeconds = 0
        heardSound = true
    }

    /// The page's "stopped": the last chunk it made, how many it dropped, and what an interruption
    /// cost (`KeyboardCaptureLossMeter`).
    public mutating func stopped(
        lastSequence: Int?,
        dropped: Int?,
        zeroSeconds: Double? = nil,
        missingSeconds: Double? = nil,
        missingAtStopSeconds: Double? = nil
    ) {
        finalSequence = lastSequence ?? highestSequence
        pageDropped += max(0, dropped ?? 0)
        if let zeroSeconds { pageZeroSeconds = (pageZeroSeconds ?? 0) + max(0, zeroSeconds) }
        if let missingSeconds { pageMissingSeconds = (pageMissingSeconds ?? 0) + max(0, missingSeconds) }
        pageMissingAtStopSeconds = missingAtStopSeconds.map { min(max(0, $0), pageMissingSeconds ?? 0) }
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

    /// Seconds of exact zeros inside the capture: the page's measure, else the all-zero chunks.
    public var zeroSeconds: Double { pageZeroSeconds ?? silentChunkSeconds }

    /// Capture time that never reached the keyboard, as the page estimated it (nil without its "stopped").
    public var missingSeconds: Double? { pageMissingSeconds }

    /// The part of `missingSeconds` at the capture's end, still open at Stop (nil when the page
    /// didn't say: an older page, or no "stopped").
    public var missingAtStopSeconds: Double? { pageMissingAtStopSeconds }

    /// An interruption took 100 ms or more: zeros where the microphone was muted, or time missing.
    public var lostAudio: Bool {
        zeroSeconds >= KeyboardCaptureLossMeter.lossThreshold
            || (missingSeconds ?? 0) >= KeyboardCaptureLossMeter.lossThreshold
    }

    public var isComplete: Bool { stopConfirmed && droppedChunks == 0 && !lostAudio }
}
