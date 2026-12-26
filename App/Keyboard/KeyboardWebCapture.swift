import AVFAudio
import AfterwordCore
import AfterwordKeyboardKit
import Foundation
import UIKit
import WebKit

// In-keyboard microphone capture through a hidden web view. Adapted from MIT-licensed
// anomalyco/hex `KeyboardWebCapture` (see THIRD_PARTY_NOTICES.md).
//
// A keyboard extension can't run `AVAudioEngine` input, but from iOS 26 a `WKWebView` inside
// it can open the microphone with `getUserMedia`. The page posts 16-bit mono PCM chunks to the
// "afterword" script message handler; `KeyboardPCMFile` writes them to a temporary WAV that
// `KeyboardSpeechEngine` transcribes and deletes.

/// 16-bit mono PCM chunks from the page, written as a WAV file.
@MainActor
final class KeyboardPCMFile {
    let url: URL
    private var file: AVAudioFile?
    private let format: AVAudioFormat
    /// Frames that reached the file (a failed write never counts toward the duration).
    private(set) var frames: AVAudioFramePosition = 0
    private(set) var writeErrors = 0
    private(set) var dropout = KeyboardHeadsetDropout()

    init(url: URL, sampleRate: Double) throws {
        self.url = url
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true) else {
            throw CocoaError(.featureUnsupported)
        }
        self.format = format
        file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
    }

    func append(_ data: Data, checkHeadset: Bool) {
        let count = data.count / 2
        guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, let target = buffer.int16ChannelData?[0] else { return }
            memcpy(target, base, count * 2)
            if checkHeadset || dropout.firstSignalFrame == nil {
                dropout.observe(UnsafeBufferPointer(start: target, count: count), sampleRate: format.sampleRate)
            }
        }
        guard let file else { return }
        do {
            try file.write(from: buffer)
            frames += AVAudioFramePosition(count)
        } catch {
            writeErrors += 1
        }
    }

    var sampleRate: Double { format.sampleRate }

    var duration: TimeInterval { Double(frames) / max(1, format.sampleRate) }

    /// Closes the file (flushing its header) and returns the frames written.
    @discardableResult
    func close() -> AVAudioFramePosition {
        file = nil
        return frames
    }
}

/// Decides the capture page's microphone requests. It is stateless and never released, so the
/// web view always has an answer: a web view left with no UI delegate (its capture torn down or
/// released while WebKit still validates a `getUserMedia` request) falls back to WebKit's own
/// permission alert, and UIKit aborts an app extension that presents one
/// (`_UIApplicationAssertForExtensionType`, seen on the Duo on 2026-12-09).
@MainActor
private final class KeyboardCapturePermissionDelegate: NSObject, WKUIDelegate {
    /// The keyboard's own page in its main frame, as `KeyboardCapturePagePolicy` allows.
    static let page = KeyboardCapturePermissionDelegate(grants: true)
    /// After teardown: every request is denied.
    static let denyAll = KeyboardCapturePermissionDelegate(grants: false)

    private let grants: Bool

    private init(grants: Bool) {
        self.grants = grants
    }

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        // Only the keyboard's own page; the system microphone permission still applies.
        // Its exact origin (https, its host, the default port) in its main frame.
        let granted = grants && KeyboardCapturePagePolicy.grantsMicrophone(
            scheme: origin.protocol,
            host: origin.host,
            port: origin.port,
            isMainFrame: frame.isMainFrame,
            isMicrophone: type == .microphone
        )
        decisionHandler(granted ? .grant : .deny)
    }
}

@MainActor
final class KeyboardWebCapture: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    struct RouteInfo: Equatable, Sendable {
        var deviceName: String?
        var hardwareSampleRate: Double?
        var tapSampleRate: Double
        var latencyMs: Double?
        /// Requested input and what the track actually reported. A matching ID by itself
        /// doesn't prove the mic was routed correctly on iOS.
        var pinnedDevice: String?
        var inputs: String?
        var matched: Bool?
        var echoCancellation: Bool?
        var noiseSuppression: Bool?
        /// The page's own clock (ms since 1970) as `afterwordStart` began, as `getUserMedia`
        /// answered, and as the audio context was running and connected (CBT-78).
        var pageStartAt: Double?
        var microphoneAt: Double?
        var contextAt: Double?
    }

    enum Event {
        case started(sampleRate: Double, route: RouteInfo)
        /// One PCM chunk, numbered from 1 per capture (`KeyboardCaptureChunkLedger`).
        case samples(Data, peak: Float, sequence: Int?)
        /// The page sent everything it held: its last chunk's number, how many it dropped over its
        /// cap (`KeyboardCaptureChunkQueue`), and the seconds an interruption turned to exact zeros
        /// or kept from arriving at all (`KeyboardCaptureLossMeter`).
        case stopped(
            lastSequence: Int?,
            dropped: Int?,
            zeroSeconds: Double?,
            missingSeconds: Double?,
            missingAtStopSeconds: Double?,
            interrupted: Bool,
            stalled: Bool
        )
        /// What the page found WebKit able to do, as it loads (Hex #3765): Lockdown Mode leaves
        /// the keyboard with no microphone at all (`KeyboardCaptureAvailability`).
        case capability(KeyboardWebCaptureCapability)
        case failed(String)
        case processTerminated
    }

    static let messageHandlerName = "afterword"
    static let pageHost = KeyboardCapturePagePolicy.host
    static let baseURL = URL(string: "https://\(pageHost)/")
    /// The page holds at most this many PCM chunks posted but not yet acknowledged
    /// (`afterwordAck`), so a busy keyboard never piles audio up in its own memory; the rest wait
    /// in the page (`KeyboardCaptureChunkQueue`), and at Stop they all go at the keyboard's pace.
    static let maxUnackedChunks = KeyboardCaptureChunkQueue.maxUnackedChunks
    static let maxPendingChunks = KeyboardCaptureChunkQueue.maxPendingChunks

    private struct DetachBox: @unchecked Sendable {
        let webView: WKWebView
    }

    var onEvent: ((Event) -> Void)?
    private let webView: WKWebView
    nonisolated(unsafe) private var isTornDown = false
    /// The page has loaded: a start goes straight to `getUserMedia` (CBT-78).
    private(set) var isLoaded = false
    private var startWhenLoaded: KeyboardMicrophoneSetting.Choice?

    init(host: UIView) {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 2, height: 2), configuration: configuration)
        super.init()
        configuration.userContentController.add(WeakMessageHandler(self), name: Self.messageHandlerName)
        webView.navigationDelegate = self
        webView.uiDelegate = KeyboardCapturePermissionDelegate.page
        webView.isUserInteractionEnabled = false
        webView.isAccessibilityElement = false
        webView.alpha = 0.02
        host.addSubview(webView)
        webView.loadHTMLString(Self.page, baseURL: Self.baseURL)
    }

    func start(_ choice: KeyboardMicrophoneSetting.Choice) {
        guard isLoaded else {
            startWhenLoaded = choice
            return
        }
        webView.callAsyncJavaScript(
            "afterwordStart(phone, headset, processVoice)",
            arguments: ["phone": choice.preferIPhone, "headset": choice.headset ?? "", "processVoice": choice.voiceProcessing],
            in: nil, in: .page, completionHandler: nil
        )
    }

    /// Stops after the page flushes the buffer its processor still holds (at most one buffer at
    /// the capture's rate, and 250 ms or more) and sends every chunk still waiting, then "stopped".
    func stop() {
        startWhenLoaded = nil
        webView.evaluateJavaScript("afterwordStop()")
    }

    func attach(to host: UIView) {
        if webView.superview !== host { host.addSubview(webView) }
    }

    deinit {
        guard !isTornDown else { return }
        isTornDown = true
        let box = DetachBox(webView: webView)
        if Thread.isMainThread {
            MainActor.assumeIsolated { Self.detach(box.webView) }
        } else {
            Task { @MainActor in Self.detach(box.webView) }
        }
    }

    /// Takes the web view out of the keyboard and releases its content process.
    func tearDown() {
        guard !isTornDown else { return }
        isTornDown = true
        onEvent = nil
        startWhenLoaded = nil
        Self.detach(webView)
    }

    private static func detach(_ webView: WKWebView) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        // Never nil: a request still in flight gets a denial, not WebKit's alert.
        webView.uiDelegate = KeyboardCapturePermissionDelegate.denyAll
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName)
        webView.removeFromSuperview()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoaded = true
        if let choice = startWhenLoaded {
            startWhenLoaded = nil
            start(choice)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isLoaded = false
        onEvent?(.processTerminated)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "started":
            let tapRate = (body["rate"] as? Double) ?? 48_000
            let trackRate = (body["trackRate"] as? Double).flatMap { $0 > 0 ? $0 : nil }
            let latencyMs = (body["latencyMs"] as? Double).flatMap { $0 >= 0 ? $0 : nil }
            let label = AudioRouteDiagnostics.sanitize(body["label"] as? String)
            let route = RouteInfo(
                deviceName: label,
                hardwareSampleRate: trackRate,
                tapSampleRate: tapRate,
                latencyMs: latencyMs,
                pinnedDevice: (body["pinned"] as? String).map { AudioRouteDiagnostics.sanitize($0) ?? "" },
                inputs: AudioRouteDiagnostics.sanitize(body["inputs"] as? String),
                matched: body["matched"] as? Bool,
                echoCancellation: body["echoCancellation"] as? Bool,
                noiseSuppression: body["noiseSuppression"] as? Bool,
                pageStartAt: body["t0"] as? Double,
                microphoneAt: body["tMic"] as? Double,
                contextAt: body["tCtx"] as? Double
            )
            onEvent?(.started(sampleRate: tapRate, route: route))
        case "pcm":
            let sequence = body["seq"] as? Int
            if let sequence {
                // Acknowledge first, so the page can post the next chunk while this one is written.
                webView.evaluateJavaScript("afterwordAck(\(sequence))")
            }
            guard let encoded = body["data"] as? String, let data = Data(base64Encoded: encoded) else { return }
            onEvent?(.samples(data, peak: Float((body["peak"] as? Double) ?? 0), sequence: sequence))
        case "stopped":
            onEvent?(.stopped(
                lastSequence: body["last"] as? Int,
                dropped: body["dropped"] as? Int,
                zeroSeconds: body["zeroSeconds"] as? Double,
                missingSeconds: body["missingSeconds"] as? Double,
                missingAtStopSeconds: body["missingAtStopSeconds"] as? Double,
                interrupted: body["interrupted"] as? Bool ?? false,
                stalled: body["stalled"] as? Bool ?? false
            ))
        case "capability":
            onEvent?(.capability(KeyboardWebCaptureCapability(
                hasGetUserMedia: (body["mic"] as? Bool) ?? false,
                hasAudioContext: (body["audio"] as? Bool) ?? false
            )))
        case "error":
            onEvent?(.failed((body["message"] as? String) ?? "unknown"))
        default:
            break
        }
    }

    private static let page = """
    <!doctype html><meta charset="utf-8"><script>
    let ctx, stream, source, node, running = false, generation = 0, revive = null, rate = 0;
    // A stop waiting for the buffer the processor still holds, and its end, which a new start waits for.
    let flushed = null, stopping = null;
    let constraints = null, mutedAt = 0, reopening = false, nextReopen = 0, backoff = 1000;
    // What an interruption costs this capture (zeros, and time no buffer came), for "stopped".
    let meter = null, interrupted = false, headsetInput = false, stalled = false;
    const post = (m) => webkit.messageHandlers.afterword.postMessage(m);
    // Lockdown Mode leaves WebKit without getUserMedia and the Web Audio API, which no keyboard
    // API reports: the page says so once as it loads (Hex #3765), before any start.
    post({ type: "capability", mic: !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia), audio: typeof AudioContext !== "undefined" });
    \(KeyboardCaptureChunkQueue.script)
    \(KeyboardCaptureLossMeter.script)
    // Cut the processor handoff to ~43 ms at 24/48 kHz. Preserve the queue's original
    // capacity in *samples* and account for the actual buffer size in the loss meter.
    let sequence = 0, bufferFrames = 2048;
    const makeQueue = () => makeAfterwordChunkQueue(post, \(maxUnackedChunks), \(maxPendingChunks) * 4096 / bufferFrames);
    let chunks = makeQueue();
    function postChunk(chunk) { chunks.push(chunk); }
    function afterwordAck(seq) { chunks.ack(); }
    // Everything still waiting goes before "stopped", at the keyboard's pace. A keyboard that
    // stops acknowledging for 2 s is sent the rest at once rather than lose it.
    function drainChunks() {
      return new Promise((resolve) => {
        let last = -1, idle = 0;
        const watch = setInterval(() => {
          const left = chunks.pendingCount();
          if (left === 0) return;
          if (left === last) { if (++idle >= 8) chunks.flushAll(); } else { idle = 0; last = left; }
        }, 250);
        chunks.drain(() => { clearInterval(watch); resolve(); });
      });
    }
    const release = (s, c) => {
      if (s) s.getTracks().forEach((t) => t.stop());
      if (c) c.close().catch(() => {});
    };
    const track = () => stream && stream.getAudioTracks()[0];
    function listen(t) {
      t.onmute = () => { if (t === track()) { mutedAt = Date.now(); interrupted = true; } };
      t.onended = () => { if (t === track()) interrupted = true; };
      // Back by itself: no longer muted (the backoff starts over once real audio comes).
      t.onunmute = () => { if (t === track()) mutedAt = 0; };
    }
    function makeNode(c) {
      const n = c.createScriptProcessor(bufferFrames, 1, 1);
      n.onaudioprocess = (event) => {
        if (!running && !flushed) return;
        const input = event.inputBuffer.getChannelData(0);
        const pcm = new Int16Array(input.length);
        let peak = 0;
        for (let i = 0; i < input.length; i++) {
          const v = Math.max(-1, Math.min(1, input[i]));
          peak = Math.max(peak, Math.abs(v));
          pcm[i] = v < 0 ? v * 0x8000 : v * 0x7fff;
        }
        if (meter) meter.buffer(pcm, performance.now());
        if (headsetInput && meter && meter.stalled()) heal();
        // Real audio: the microphone works, so a later interruption's reopens start over.
        if (peak > 0 && !meter?.stalled()) { nextReopen = 0; backoff = 1000; }
        const bytes = new Uint8Array(pcm.buffer);
        let binary = "";
        for (let i = 0; i < bytes.length; i += 0x8000) binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
        postChunk({ type: "pcm", data: btoa(binary), peak, seq: ++sequence });
        if (flushed) flushed();
      };
      return n;
    }
    // Another sound (a notification, an alarm, a call, another app's audio) can suspend the
    // context and mute or end the track. Every 250 ms, and at once when the context changes state:
    // resume a context that isn't running, rebuild one that closed, then reopen the microphone for
    // a track that ended or stayed muted 300 ms. Reopens back off (1, 2, 4, then every 8 s) until
    // real audio (a buffer that isn't all zeros) comes again, which starts over.
    function heal() {
      if (!running || !ctx) return;
      if (ctx.state !== "running") interrupted = true;
      if (ctx.state === "closed") {
        if (!reopening) rebuild();
        return;
      }
      if (ctx.state !== "running") {
        ctx.resume().catch(() => {});
        return;
      }
      const t = track();
      const ended = !t || t.readyState === "ended";
      const silentLink = !ended && !t.muted && headsetInput && meter && meter.stalled();
      if (!ended && !silentLink && !(t.muted && Date.now() - mutedAt >= 300)) return;
      if (reopening || Date.now() < nextReopen) return;
      reopen(silentLink);
    }
    // A closed context can't resume: open a new one at the same sample rate (so the recording
    // keeps its rate) on the same microphone, or report the capture as failed.
    async function rebuild() {
      reopening = true;
      const start = generation;
      try {
        const c = new AudioContext({ sampleRate: rate });
        await c.resume();
        if (start !== generation || !running) return release(null, c);
        try { node && node.disconnect(); source && source.disconnect(); } catch (e) {}
        if (!track() || track().readyState === "ended") {
          const s = await navigator.mediaDevices.getUserMedia(constraints);
          if (start !== generation || !running) return release(s, c);
          release(stream);
          stream = s;
          listen(track());
        }
        ctx = c;
        ctx.onstatechange = () => heal();
        source = ctx.createMediaStreamSource(stream);
        node = makeNode(ctx);
        source.connect(node);
        node.connect(ctx.destination);
        mutedAt = Date.now();
      } catch (error) {
        if (start !== generation) return;
        running = false;
        if (revive) { clearInterval(revive); revive = null; }
        post({ type: "error", message: "audio context closed: " + ((error && error.message) || String(error)) });
      } finally {
        // A stop (and maybe a new start) since this began owns the state now.
        if (start === generation) reopening = false;
      }
    }
    async function reopen(silentLink) {
      if (silentLink) stalled = true;
      else interrupted = true;
      reopening = true;
      const start = generation;
      let kept = false, replacement = null;
      try {
        // Keep recording the old track until its replacement is connected. A stalled
        // but still live headset gets a fresh track on that same input when identifiable.
        const id = silentLink && track().getSettings().deviceId;
        const request = id ? { audio: { ...constraints.audio, deviceId: { exact: id } } } : constraints;
        replacement = await navigator.mediaDevices.getUserMedia(request);
        if (start !== generation || !running) return release(replacement);
        const t = track();
        if (t && t.readyState === "live" && !t.muted && !(silentLink && meter.stalled())) {
          kept = true;
          return release(replacement);
        }
        const next = ctx.createMediaStreamSource(replacement);
        next.connect(node);
        const old = stream;
        try { source.disconnect(); } catch (e) {}
        stream = replacement;
        source = next;
        listen(track());
        mutedAt = Date.now();
        release(old);
      } catch (error) {
        if (replacement !== stream) release(replacement);
      } finally {
        // A stop (and maybe a new start) since this began owns the state now. A new microphone
        // isn't proof of audio (it can come back muted, or silent): the next reopen waits out the
        // backoff unless real audio arrives first.
        if (start === generation) {
          reopening = false;
          if (!kept) {
            nextReopen = Date.now() + backoff;
            backoff = Math.min(8000, backoff * 2);
          }
        }
      }
    }
    // Device discovery never opens a mic. Before permission WebKit may redact labels.
    // Request the best known input ONCE. Never wait for discovery or switch to enforce a preference after speech begins.
    let microphones = [];
    async function refreshInputs() {
      const devices = await navigator.mediaDevices.enumerateDevices();
      microphones = devices.filter((d) => d.kind === "audioinput" && d.deviceId && d.label);
    }
    function discover() { refreshInputs().catch(() => {}); }
    if (navigator.mediaDevices && navigator.mediaDevices.enumerateDevices) {
      discover();
      navigator.mediaDevices.addEventListener("devicechange", discover);
    }
    function preferredInput(phone, headset) {
      if (phone) return microphones.find((d) => /iphone|built-in/i.test(d.label));
      if (!headset) return null;
      const named = microphones.find((d) => d.label.toLowerCase() === headset.toLowerCase());
      if (named || !/airpods/i.test(headset)) return named;
      const pods = microphones.filter((d) => /airpods/i.test(d.label));
      return pods.length === 1 ? pods[0] : null;
    }
    async function afterwordStart(preferIPhone, headset, processVoice) {
      const t0 = Date.now();
      const requested = generation;
      while (stopping) await stopping;
      if (running || requested !== generation) return;
      running = true;
      interrupted = stalled = false;
      headsetInput = !!headset && !preferIPhone;
      const start = ++generation;
      const stale = () => start !== generation;
      let s = null, c = null;
      try {
        const device = preferredInput(preferIPhone, headset);
        const audio = { channelCount: 1, echoCancellation: processVoice, noiseSuppression: processVoice, autoGainControl: false };
        // "ideal" lets WebKit pick a live input if the cached device just went away.
        if (device) audio.deviceId = { ideal: device.deviceId };
        const opened = { audio };
        const inputs = microphones.map((d) => d.label).join(" | ");
        const opening = navigator.mediaDevices.getUserMedia(opened);
        // Prepare the graph while the call link comes up. No session is opened before the press.
        try { c = new AudioContext({ latencyHint: "interactive" }); }
        catch (_) { /* A context may require a microphone grant. Retry after it. */ }
        ctx = c; // Stop can close it even while permission is pending.
        s = await opening;
        if (stale()) return release(s, c);
        const tMic = Date.now();
        if (!c) c = new AudioContext();
        stream = s;
        ctx = c;
        if (c.state !== "running") await c.resume();
        if (stale()) return release(s, c);
        rate = ctx.sampleRate;
        constraints = opened;
        mutedAt = Date.now();
        sequence = 0;
        bufferFrames = rate >= 44100 ? 2048 : rate >= 22050 ? 1024 : 512;
        chunks = makeQueue();
        meter = makeAfterwordLossMeter(rate, bufferFrames);
        listen(track());
        source = ctx.createMediaStreamSource(stream);
        node = makeNode(ctx);
        source.connect(node);
        node.connect(ctx.destination);
        ctx.onstatechange = () => heal();
        revive = setInterval(heal, 250);
        const activeTrack = track();
        const trackSettings = (activeTrack && activeTrack.getSettings) ? activeTrack.getSettings() : {};
        const trackLabel = (activeTrack && activeTrack.label) ? activeTrack.label : "";
        const trackRate = typeof trackSettings.sampleRate === "number" ? trackSettings.sampleRate : 0;
        const inputLatencySec = typeof trackSettings.latency === "number" && trackSettings.latency >= 0
          ? trackSettings.latency
          : (typeof ctx.baseLatency === "number" && ctx.baseLatency >= 0 ? ctx.baseLatency : -1);
        post({
          type: "started",
          rate: ctx.sampleRate,
          label: trackLabel,
          trackRate,
          latencyMs: inputLatencySec >= 0 ? inputLatencySec * 1000 : -1,
          pinned: device ? device.label : "",
          inputs,
          matched: device && trackSettings.deviceId ? device.deviceId === trackSettings.deviceId : null,
          echoCancellation: trackSettings.echoCancellation ?? null,
          noiseSuppression: trackSettings.noiseSuppression ?? null,
          t0,
          tMic,
          tCtx: Date.now()
        });
        discover();
      } catch (error) {
        if (stale()) return release(s, c);
        running = false;
        release(s, c);
        ctx = stream = source = node = constraints = null;
        post({ type: "error", message: (error && (error.name + ": " + error.message)) || String(error) });
      }
    }
    // Wait for the last processor buffer so the recording keeps its end.
    async function afterwordStop() {
      generation++;
      const wasRunning = running;
      running = false;
      if (revive) { clearInterval(revive); revive = null; }
      // Loss is counted up to the stop; the flush and the drain below aren't a gap.
      const lost = wasRunning ? meter : null;
      if (lost) lost.end(performance.now());
      if (flushed) flushed();
      let done = () => {};
      if (wasRunning) stopping = new Promise((resolve) => (done = resolve));
      if (wasRunning && node && ctx && ctx.state === "running") {
        const flushMs = Math.max(250, Math.ceil(bufferFrames / (rate || 48000) * 1000) + 100);
        await new Promise((resolve) => {
          const timer = setTimeout(() => flushed && flushed(), flushMs);
          flushed = () => { clearTimeout(timer); flushed = null; resolve(); };
        });
      }
      try { node && node.disconnect(); source && source.disconnect(); } catch (e) {}
      if (stream) stream.getTracks().forEach((t) => t.stop());
      if (ctx) { try { await ctx.close(); } catch (e) {} }
      ctx = stream = source = node = constraints = null;
      reopening = false;
      nextReopen = 0;
      backoff = 1000;
      // Everything still waiting goes before "stopped", so the recording keeps its end; "stopped"
      // names the last chunk and how many were dropped, so the keyboard knows it has them all.
      await drainChunks();
      const loss = lost ? lost.result() : null;
      if (lost) meter = null;
      if (wasRunning) post({
        type: "stopped",
        last: sequence,
        dropped: chunks.dropped(),
        interrupted,
        stalled,
        zeroSeconds: loss ? loss.zeroSeconds : null,
        missingSeconds: loss ? loss.missingSeconds : null,
        missingAtStopSeconds: loss ? loss.missingAtStopSeconds : null
      });
      if (wasRunning) stopping = null;
      done();
    }
    </script>
    """
}

/// Holds the capture weakly so the web view's user content controller doesn't retain it.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}
