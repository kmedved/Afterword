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
            if checkHeadset {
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
        /// When requesting the iPhone microphone: the input the page asked for by name
        /// ("" when it found none), and every input WebKit listed (CBT-71).
        var pinnedDevice: String?
        var inputs: String?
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
        case stopped(lastSequence: Int?, dropped: Int?, zeroSeconds: Double?, missingSeconds: Double?)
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

    var onEvent: ((Event) -> Void)?
    private let webView: WKWebView
    /// The page has loaded: a start goes straight to `getUserMedia` (CBT-78).
    private(set) var isLoaded = false
    private var startWhenLoaded = false
    private var preferIPhoneMic = false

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

    /// Opens the microphone (once the page has loaded) and starts posting PCM. `preferIPhoneMic`
    /// asks WebKit for the iPhone's own microphone by name, even with AirPods connected (CBT-71).
    func start(preferIPhoneMic: Bool = false) {
        self.preferIPhoneMic = preferIPhoneMic
        guard isLoaded else {
            startWhenLoaded = true
            return
        }
        webView.evaluateJavaScript("afterwordStart(\(preferIPhoneMic))")
    }

    /// Stops after the page flushes the buffer its processor still holds (at most one buffer at
    /// the capture's rate, and 250 ms or more) and sends every chunk still waiting, then "stopped".
    func stop() {
        startWhenLoaded = false
        webView.evaluateJavaScript("afterwordStop()")
    }

    func attach(to host: UIView) {
        if webView.superview !== host { host.addSubview(webView) }
    }

    /// Takes the web view out of the keyboard and releases its content process.
    func tearDown() {
        onEvent = nil
        startWhenLoaded = false
        webView.stopLoading()
        webView.navigationDelegate = nil
        // Never nil: a request still in flight gets a denial, not WebKit's alert.
        webView.uiDelegate = KeyboardCapturePermissionDelegate.denyAll
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName)
        webView.removeFromSuperview()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoaded = true
        if startWhenLoaded {
            startWhenLoaded = false
            start(preferIPhoneMic: preferIPhoneMic)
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
                missingSeconds: body["missingSeconds"] as? Double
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
    let meter = null;
    const post = (m) => webkit.messageHandlers.afterword.postMessage(m);
    // Lockdown Mode leaves WebKit without getUserMedia and the Web Audio API, which no keyboard
    // API reports: the page says so once as it loads (Hex #3765), before any start.
    post({ type: "capability", mic: !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia), audio: typeof AudioContext !== "undefined" });
    \(KeyboardCaptureChunkQueue.script)
    \(KeyboardCaptureLossMeter.script)
    // PCM chunks posted but not acknowledged by the keyboard (at most \(maxUnackedChunks)), and
    // those waiting for room (at most \(maxPendingChunks), about 87 s; past that each one dropped
    // is counted and reported with "stopped").
    let sequence = 0;
    const chunks = makeAfterwordChunkQueue(post, \(maxUnackedChunks), \(maxPendingChunks));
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
    const audio = { channelCount: 1, echoCancellation: false, noiseSuppression: false, autoGainControl: false };
    const track = () => stream && stream.getAudioTracks()[0];
    function listen(t) {
      t.onmute = () => { if (t === track()) mutedAt = Date.now(); };
      // Back by itself: no longer muted (the backoff starts over once real audio comes).
      t.onunmute = () => { if (t === track()) mutedAt = 0; };
    }
    function makeNode(c) {
      const n = c.createScriptProcessor(4096, 1, 1);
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
        // Real audio: the microphone works, so a later interruption's reopens start over.
        if (peak > 0) { nextReopen = 0; backoff = 1000; }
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
      if (!ended && !(t.muted && Date.now() - mutedAt >= 300)) return;
      if (reopening || Date.now() < nextReopen) return;
      reopen();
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
    async function reopen() {
      reopening = true;
      const start = generation;
      let kept = false;
      try {
        const s = await navigator.mediaDevices.getUserMedia(constraints);
        if (start !== generation || !running) return release(s);
        const t = track();
        // The microphone came back by itself while this waited: it stays, the new one goes.
        if (t && t.readyState === "live" && !t.muted) {
          kept = true;
          return release(s);
        }
        const old = stream;
        try { source.disconnect(); } catch (e) {}
        stream = s;
        source = ctx.createMediaStreamSource(s);
        source.connect(node);
        listen(track());
        mutedAt = Date.now();
        release(old);
      } catch (error) {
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
    // WebKit may hide input labels until the first microphone grant.
    const pinnedTo = (id) => Object.assign({}, audio, { deviceId: { exact: id } });
    function rememberedMic() {
      try { return localStorage.getItem("afterword.iPhoneMic") || null; } catch (e) { return null; }
    }
    function rememberMic(id) {
      try { if (id) { localStorage.setItem("afterword.iPhoneMic", id); } else { localStorage.removeItem("afterword.iPhoneMic"); } } catch (e) {}
    }
    async function iPhoneMicrophone() {
      const inputs = (await navigator.mediaDevices.enumerateDevices()).filter((d) => d.kind === "audioinput");
      const mic = inputs.find((d) => /iphone|built-in/i.test(d.label || ""));
      return { id: mic ? mic.deviceId : null, label: mic ? mic.label : "", all: inputs.map((d) => d.label || "?").join(" | ") };
    }
    // Cache an already visible iPhone input while the page loads. No mic request, audio
    // sample or lookup to await at touch-down. An initial grant can populate it below.
    if (!rememberedMic() && navigator.mediaDevices && navigator.mediaDevices.enumerateDevices) {
      iPhoneMicrophone().then((mic) => { if (mic.id && !running) rememberMic(mic.id); }).catch(() => {});
    }
    async function afterwordStart(preferIPhone) {
      const t0 = Date.now();
      while (stopping) await stopping;
      if (running) return;
      running = true;
      // A stop while this start waits makes it stale: it releases what it opened.
      const start = ++generation;
      const stale = () => start !== generation;
      let s = null, c = null, opened = { audio }, pinned = null, inputs = null;
      try {
        // Go straight to the iPhone's own microphone once its device
        // is known, never the AirPods first. Opening those and then switching took about 2 s, and
        // every sentence lost its start (CBT-71 round 2).
        const known = preferIPhone ? rememberedMic() : null;
        if (known) {
          s = await navigator.mediaDevices.getUserMedia({ audio: pinnedTo(known) }).catch(() => null);
          if (stale()) return release(s);
          if (s) {
            opened = { audio: pinnedTo(known) };
            const t = s.getAudioTracks()[0];
            pinned = (t && t.label) || "remembered";
          } else {
            rememberMic(null);
          }
        }
        if (!s) {
          s = await navigator.mediaDevices.getUserMedia({ audio });
          if (stale()) return release(s);
          // The first time (or after the remembered device went away): find the iPhone's
          // microphone among the inputs, remember it, and open it by its device.
          if (preferIPhone) {
            const mic = await iPhoneMicrophone();
            if (stale()) return release(s);
            pinned = mic.label;
            inputs = mic.all;
            if (mic.id) {
              rememberMic(mic.id);
              const current = s.getAudioTracks()[0];
              if (!current || current.getSettings().deviceId !== mic.id) {
                release(s);
                s = null;
                s = await navigator.mediaDevices.getUserMedia({ audio: pinnedTo(mic.id) });
                if (stale()) return release(s);
              }
              opened = { audio: pinnedTo(mic.id) };
            }
          }
        }
        const tMic = Date.now();
        c = new AudioContext();
        await c.resume();
        if (stale()) return release(s, c);
        stream = s;
        ctx = c;
        rate = ctx.sampleRate;
        constraints = opened;
        mutedAt = Date.now();
        sequence = 0;
        chunks.reset();
        meter = makeAfterwordLossMeter(rate, 4096);
        ctx.onstatechange = () => heal();
        listen(track());
        source = ctx.createMediaStreamSource(stream);
        node = makeNode(ctx);
        source.connect(node);
        node.connect(ctx.destination);
        revive = setInterval(heal, 250);
        const activeTrack = track();
        const trackSettings = (activeTrack && activeTrack.getSettings) ? activeTrack.getSettings() : {};
        const trackLabel = (activeTrack && activeTrack.label) ? String(activeTrack.label) : "";
        if (!preferIPhone && trackSettings.deviceId && /iphone|built-in/i.test(trackLabel)) {
          rememberMic(trackSettings.deviceId);
        }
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
          pinned,
          inputs,
          t0,
          tMic,
          tCtx: Date.now()
        });
      } catch (error) {
        if (stale()) return release(s, c);
        running = false;
        if (s !== stream) release(s, c);
        post({ type: "error", message: (error && (error.name + ": " + error.message)) || String(error) });
      }
    }
    // The processor hands audio over 4,096 samples at a time, so at a stop it still holds the
    // end of what was said: wait for that buffer (one buffer at the capture's rate and a margin,
    // never less than 250 ms: 356 ms at 16 kHz, 612 ms at 8 kHz) before releasing the microphone.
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
        const flushMs = Math.max(250, Math.ceil(4096 / (rate || 48000) * 1000) + 100);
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
        zeroSeconds: loss ? loss.zeroSeconds : null,
        missingSeconds: loss ? loss.missingSeconds : null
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
