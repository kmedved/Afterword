import Foundation

/// Privacy-safe microphone and audio-route diagnostics shared across Mac PTT, iPhone Warm Session,
/// iPhone Native Recorder, and iPhone Keyboard WebKit capture.
///
/// Never holds audio samples or transcript text; free-text fields (`deviceName`, `transport`) are
/// sanitized to single-line bounded labels.
public struct AudioRouteDiagnostics: Equatable, Sendable {
    public static let maxLabelLength = 64

    /// Capture surface identifier (e.g. `"mac-ptt"`, `"iphone-warm"`, `"iphone-recorder"`, `"keyboard-webkit"`).
    public var surface: String
    /// Active input device or port name (e.g. `"AirPods Pro"`, `"MacBook Pro Microphone"`).
    public var deviceName: String?
    /// Transport or port type (e.g. `"builtIn"`, `"bluetooth"`, `"bluetoothLE"`, `"BluetoothHFP"`, `"webkit"`).
    public var transport: String?
    /// Hardware / audio-session sample rate in Hz, when reported.
    public var hardwareSampleRate: Double?
    /// Tap / processing sample rate in Hz, when reported.
    public var tapSampleRate: Double?
    /// Tap channel count, when reported.
    public var tapChannels: Int?
    /// Estimated input or IO latency in milliseconds, when reported.
    public var inputLatencyMs: Double?
    /// Audio IO buffer duration in milliseconds, when reported.
    public var ioBufferMs: Double?
    /// iOS 26+ `AVAudioSessionPortExtensionBluetoothMicrophone.highQualityRecording.isSupported`.
    public var btHighQualitySupported: Bool?
    /// iOS 26+ `AVAudioSessionPortExtensionBluetoothMicrophone.highQualityRecording.isEnabled`.
    public var btHighQualityEnabled: Bool?
    /// Whether the iPhone recorder requested high-quality Bluetooth input.
    public var btHighQualityRequested: Bool?
    /// Whether Mac Bluetooth built-in-mic override was active (`nil` on iOS).
    public var preferBuiltInWithBluetooth: Bool?

    public init(
        surface: String,
        deviceName: String? = nil,
        transport: String? = nil,
        hardwareSampleRate: Double? = nil,
        tapSampleRate: Double? = nil,
        tapChannels: Int? = nil,
        inputLatencyMs: Double? = nil,
        ioBufferMs: Double? = nil,
        btHighQualitySupported: Bool? = nil,
        btHighQualityEnabled: Bool? = nil,
        btHighQualityRequested: Bool? = nil,
        preferBuiltInWithBluetooth: Bool? = nil
    ) {
        self.surface = Self.sanitize(surface) ?? "unknown"
        self.deviceName = Self.sanitize(deviceName)
        self.transport = Self.sanitize(transport)
        self.hardwareSampleRate = hardwareSampleRate
        self.tapSampleRate = tapSampleRate
        self.tapChannels = tapChannels
        self.inputLatencyMs = inputLatencyMs
        self.ioBufferMs = ioBufferMs
        self.btHighQualitySupported = btHighQualitySupported
        self.btHighQualityEnabled = btHighQualityEnabled
        self.btHighQualityRequested = btHighQualityRequested
        self.preferBuiltInWithBluetooth = preferBuiltInWithBluetooth
    }

    /// Single-line structured key=value log string (never audio or transcript text).
    public var logLine: String {
        var parts: [String] = ["route[\(surface)]"]
        parts.append("device=\(Self.quote(deviceName ?? "unknown"))")
        parts.append("transport=\(transport ?? "unknown")")
        if let hw = hardwareSampleRate, hw > 0 {
            parts.append("hwSR=\(Int(hw.rounded()))")
        } else {
            parts.append("hwSR=unknown")
        }
        if let tap = tapSampleRate, tap > 0 {
            parts.append("tapSR=\(Int(tap.rounded()))")
        }
        if let ch = tapChannels, ch > 0 {
            parts.append("ch=\(ch)")
        }
        if let lat = inputLatencyMs, lat >= 0 {
            parts.append("latencyMs=\(String(format: "%.1f", lat))")
        }
        if let buf = ioBufferMs, buf >= 0 {
            parts.append("ioBufMs=\(String(format: "%.1f", buf))")
        }
        if let hqSupported = btHighQualitySupported {
            parts.append("btHQSupported=\(hqSupported)")
        }
        if let hqEnabled = btHighQualityEnabled {
            parts.append("btHQEnabled=\(hqEnabled)")
        }
        if let btHighQualityRequested {
            parts.append("btHighQualityRequested=\(btHighQualityRequested)")
        }
        if let preferBuiltInWithBluetooth {
            parts.append("preferBuiltInBT=\(preferBuiltInWithBluetooth)")
        }
        return parts.joined(separator: " ")
    }

    /// Sanitizes a device/port label to a bounded single-line string safe for logs and UI status.
    public static func sanitize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let singleLine = raw
            .split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return nil }
        return String(singleLine.prefix(maxLabelLength))
    }

    private static func quote(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\"", with: "'")
        return "\"\(escaped)\""
    }
}
