#if !os(watchOS)
import AfterwordCore
import AVFAudio
import AVFoundation
import CoreMedia
import Foundation

/// Imports external audio files (`.aac`, `.m4a`, `.caf`, `.wav`, `.mp3`, etc.) and video files
/// (`.mp4`, `.mov`, `.m4v`, screen recordings, WhatsApp/Photos videos) directly into Afterword,
/// extracting the audio track into 24 kHz mono ADTS `.aac` so Mac and iPhone can transcribe any clip.
enum AudioImportService {
    enum ImportError: LocalizedError {
        case unreadableAudio(String)
        case noAudioTrack
        case emptyAudio
        /// An uncompressed PCM file ended before its header's frame count. Never retried through `AVAssetReader`,
        /// which would silently import the truncated prefix.
        case truncatedAudio(decodedFrames: Int64, expectedFrames: Int64)

        var errorDescription: String? {
            switch self {
            case .unreadableAudio(let detail): return "Could not read media file: \(detail)"
            case .noAudioTrack: return "The selected video does not contain an audio track."
            case .emptyAudio: return "The selected file contains no audio frames."
            case .truncatedAudio(let decoded, let expected):
                return "Audio file appears truncated (\(decoded) of \(expected) frames decoded)."
            }
        }
    }

    static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "avi", "3gp", "3g2", "ts", "mts", "webm", "mpeg", "mpg"
    ]

    struct PreparedImport: Sendable {
        let manifest: RecordingManifest
        let audioURL: URL
        let tempDirectoryURL: URL
    }

    /// Reads an external audio or video URL (handling security-scoped access), archives directly if already
    /// an allowed audio container (`.aac`, `.m4a`, `.caf`), or extracts/transcodes cleanly into 24 kHz mono ADTS `.aac`.
    /// `recordingID` lets a retried import (e.g. a Share Sheet item re-imported after a crash) reuse the same
    /// identity instead of creating a duplicate recording.
    static func prepareImport(
        from sourceURL: URL,
        device: SourceDevice,
        titleOverride: String? = nil,
        recordingID: UUID? = nil
    ) async throws -> PreparedImport {
        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess { sourceURL.stopAccessingSecurityScopedResource() }
        }

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("AfterwordImport-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

        do {
            let ext = sourceURL.pathExtension.lowercased()
            let archiveFilename: String
            let preparedURL: URL

            if videoExtensions.contains(ext) {
                archiveFilename = AudioCaptureConfiguration.adtsAACFilename
                preparedURL = tempDir.appendingPathComponent(archiveFilename)
                try await extractAudioTrackToADTS(sourceURL: sourceURL, destinationURL: preparedURL)
            } else if AudioCaptureConfiguration.allowedExtensions.contains(ext) {
                archiveFilename = "audio.\(ext)"
                preparedURL = tempDir.appendingPathComponent(archiveFilename)
                try fm.copyItem(at: sourceURL, to: preparedURL)
                // Kept as-is, so nothing has decoded it: a file cut short (an interrupted copy or download) can
                // still report its full length.
                try verifyDecodesToEnd(preparedURL)
            } else {
                // Convert WAV, MP3, AIFF, FLAC, etc. into standard 24 kHz / 48 kbps mono ADTS `.aac`.
                archiveFilename = AudioCaptureConfiguration.adtsAACFilename
                preparedURL = tempDir.appendingPathComponent(archiveFilename)
                do {
                    try transcodeAudioFileToADTS(sourceURL: sourceURL, destinationURL: preparedURL)
                } catch let error as ImportError {
                    // Never fall back past an explicit audio integrity failure (a truncated PCM/WAV file).
                    if case .truncatedAudio = error {
                        throw error
                    }
                    try? fm.removeItem(at: preparedURL)
                    try await extractAudioTrackToADTS(sourceURL: sourceURL, destinationURL: preparedURL)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Fall back to AVAssetReader when AVAudioFile cannot open the container directly
                    // (e.g., video files with unknown extensions or exotic MP4/3GP voice memos).
                    try? fm.removeItem(at: preparedURL)
                    try await extractAudioTrackToADTS(sourceURL: sourceURL, destinationURL: preparedURL)
                }
            }

            let audioFile: AVAudioFile
            do {
                audioFile = try AVAudioFile(forReading: preparedURL)
            } catch {
                throw ImportError.unreadableAudio(error.localizedDescription)
            }
            guard audioFile.length > 0, audioFile.processingFormat.sampleRate > 0 else {
                throw ImportError.emptyAudio
            }

            let durationMs = Int((Double(audioFile.length) / audioFile.processingFormat.sampleRate * 1_000.0).rounded())
            let byteCount = Int64((try preparedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            guard byteCount > 0 else { throw ImportError.emptyAudio }
            let digest = try AudioDigest.sha256Hex(fileURL: preparedURL)

            let preferredTitle = (titleOverride ?? sourceURL.deletingPathExtension().lastPathComponent)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let manifest = RecordingManifest(
                id: recordingID ?? UUID(),
                createdAt: Date(),
                sourceDevice: device,
                audioFilename: archiveFilename,
                durationMs: durationMs,
                audioByteCount: byteCount,
                audioSHA256: digest,
                localeIdentifier: Locale.current.identifier,
                endReason: .userStopped,
                title: preferredTitle.isEmpty ? nil : preferredTitle,
                // Shows under Sources › Other files. No import batch: single imports still auto-transcribe.
                origin: RecordingOrigin(
                    app: .file,
                    originalFilename: sourceURL.lastPathComponent,
                    originalSHA256: AudioCaptureConfiguration.allowedExtensions.contains(ext) ? digest : nil,
                    importedAt: Date(),
                    captureDevice: .unknown
                )
            )
            return PreparedImport(manifest: manifest, audioURL: preparedURL, tempDirectoryURL: tempDir)
        } catch {
            try? fm.removeItem(at: tempDir)
            throw error
        }
    }

    /// Decodes a file kept as-is to its end and throws `.truncatedAudio` when the frames decoded fall well short
    /// of the container's frame count (AAC priming/remainder can shave a few frames, so half a second is allowed,
    /// as in the recording importer's `AudioAnalyzer`).
    private static func verifyDecodesToEnd(_ url: URL) throws {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw ImportError.unreadableAudio(error.localizedDescription)
        }
        let format = file.processingFormat
        // An empty file is reported by the length check after this.
        guard file.length > 0, format.sampleRate > 0 else { return }
        let chunk: AVAudioFrameCount = 1 << 16
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else {
            throw ImportError.unreadableAudio("Could not allocate audio buffer.")
        }
        var decoded: AVAudioFramePosition = 0
        while file.framePosition < file.length {
            buffer.frameLength = 0
            do {
                try file.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(chunk), file.length - file.framePosition)))
            } catch {
                break
            }
            if buffer.frameLength == 0 { break }
            decoded += AVAudioFramePosition(buffer.frameLength)
        }
        if decoded + AVAudioFramePosition(format.sampleRate / 2) < file.length {
            throw ImportError.truncatedAudio(decodedFrames: decoded, expectedFrames: file.length)
        }
    }

    /// Extracts audio from a video or media container via `AVAssetReader` and writes 24 kHz / 48 kbps mono
    /// ADTS `.aac` with strict error & EOF validation.
    ///
    /// Tries the enabled, decodable tracks mixed together first (what playback would hear), then each track on
    /// its own, so a Spatial Audio (APAC) track or an odd multi-track layout can't block import when a compatible
    /// track exists.
    private static func extractAudioTrackToADTS(sourceURL: URL, destinationURL: URL) async throws {
        let asset = AVURLAsset(url: sourceURL)
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.loadTracks(withMediaType: .audio)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Interruptions stay retryable; only genuinely unreadable files become permanent import errors.
            throw readerFailure(error, fallback: "Could not read the media file's tracks.")
        }
        guard !tracks.isEmpty else {
            throw ImportError.noAudioTrack
        }

        var enabledCompatible: [AVAssetTrack] = []
        var compatible: [AVAssetTrack] = []
        var spatial: [AVAssetTrack] = []
        for track in tracks {
            if await isSpatialAudioTrack(track) {
                spatial.append(track)
                continue
            }
            compatible.append(track)
            if (try? await track.load(.isEnabled)) == true {
                enabledCompatible.append(track)
            }
        }

        var candidates: [[AVAssetTrack]] = []
        if !enabledCompatible.isEmpty {
            candidates.append(enabledCompatible)
        }
        for track in compatible + spatial where !candidates.contains([track]) {
            candidates.append([track])
        }

        var firstError: Error?
        for candidate in candidates {
            try Task.checkCancellation()
            try? FileManager.default.removeItem(at: destinationURL)
            do {
                try readAudioTracks(candidate, of: asset, toADTS: destinationURL)
                return
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: destinationURL)
                throw CancellationError()
            } catch {
                if firstError == nil {
                    firstError = error
                }
            }
        }
        try? FileManager.default.removeItem(at: destinationURL)
        throw firstError ?? ImportError.noAudioTrack
    }

    private static func isSpatialAudioTrack(_ track: AVAssetTrack) async -> Bool {
        guard let descriptions = try? await track.load(.formatDescriptions) else { return false }
        let apac: AudioFormatID = 0x6170_6163 // 'apac' (Apple Positional Audio Codec)
        return descriptions.contains { description in
            CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee.mFormatID == apac
        }
    }

    private static func readAudioTracks(_ tracks: [AVAssetTrack], of asset: AVAsset, toADTS destinationURL: URL) throws {
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw ImportError.unreadableAudio(error.localizedDescription)
        }

        let targetSampleRate = AudioCaptureConfiguration.voiceDefault.sampleRateHz
        var monoLayout = AudioChannelLayout()
        monoLayout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono
        let monoLayoutData = withUnsafeBytes(of: &monoLayout) { Data($0) }
        let pcmOutputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: 1,
            AVChannelLayoutKey: monoLayoutData,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: true,
        ]
        let mixOutput = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: pcmOutputSettings)
        mixOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(mixOutput) else {
            throw ImportError.unreadableAudio("Cannot decode audio track from video container.")
        }
        reader.add(mixOutput)

        guard let pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw ImportError.unreadableAudio("Could not allocate PCM format for video extraction.")
        }

        var outputFile: AVAudioFile? = try AVAudioFile(
            forWriting: destinationURL,
            settings: AudioCaptureConfiguration.voiceDefault.avAudioRecorderAACSettings(),
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )

        guard reader.startReading() else {
            outputFile = nil
            throw readerFailure(reader.error, fallback: "Could not start reading video audio.")
        }

        var totalFramesWritten: Int64 = 0
        var reusableBuffer: AVAudioPCMBuffer?

        while let sampleBuffer = mixOutput.copyNextSampleBuffer() {
            if Task.isCancelled {
                reader.cancelReading()
                outputFile = nil
                throw CancellationError()
            }
            // Empty edits and gaps arrive as sample buffers without data; they carry no audio to copy.
            guard CMSampleBufferDataIsReady(sampleBuffer), CMSampleBufferGetDataBuffer(sampleBuffer) != nil else {
                continue
            }
            let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
            guard numSamples > 0 else { continue }
            let frameCount = AVAudioFrameCount(numSamples)

            let buffer: AVAudioPCMBuffer
            if let existing = reusableBuffer, existing.frameCapacity >= frameCount {
                buffer = existing
            } else {
                guard let fresh = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: max(frameCount, 8_192)) else {
                    reader.cancelReading()
                    outputFile = nil
                    throw ImportError.unreadableAudio("Could not allocate audio buffer for video extraction.")
                }
                reusableBuffer = fresh
                buffer = fresh
            }

            buffer.frameLength = frameCount
            let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sampleBuffer,
                at: 0,
                frameCount: Int32(numSamples),
                into: buffer.mutableAudioBufferList
            )
            guard copyStatus == noErr else {
                reader.cancelReading()
                outputFile = nil
                throw ImportError.unreadableAudio("Audio sample copy failed with status \(copyStatus).")
            }
            try outputFile?.write(from: buffer)
            totalFramesWritten += Int64(numSamples)
        }

        // Flush and close ADTS file handle before inspecting status or reading back.
        outputFile = nil

        switch reader.status {
        case .completed:
            break
        case .cancelled:
            throw CancellationError()
        case .failed:
            throw readerFailure(reader.error, fallback: "Video audio extraction failed.")
        default:
            throw ImportError.unreadableAudio("Video audio extraction did not complete cleanly.")
        }

        guard totalFramesWritten > 0 else {
            throw ImportError.emptyAudio
        }
    }

    /// Interruptions (app backgrounded, media services reset) are transient and stay retryable, so they are
    /// not wrapped as a permanent `ImportError`.
    private static func readerFailure(_ error: Error?, fallback: String) -> Error {
        #if os(iOS)
        if let avError = error as? AVError,
           [.operationInterrupted, .mediaServicesWereReset, .decoderTemporarilyUnavailable].contains(avError.code) {
            return avError
        }
        #endif
        return ImportError.unreadableAudio(error?.localizedDescription ?? fallback)
    }

    private static func transcodeAudioFileToADTS(sourceURL: URL, destinationURL: URL) throws {
        let inputFile = try AVAudioFile(forReading: sourceURL)
        let inputFormat = inputFile.processingFormat
        guard inputFile.length > 0 else { throw ImportError.emptyAudio }

        let outputFile = try AVAudioFile(
            forWriting: destinationURL,
            settings: AudioCaptureConfiguration.voiceDefault.avAudioRecorderAACSettings(),
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let outputFormat = outputFile.processingFormat
        let isLinearPCM = inputFile.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM

        if inputFormat.sampleRate == outputFormat.sampleRate,
           inputFormat.channelCount == outputFormat.channelCount,
           inputFormat.commonFormat == outputFormat.commonFormat,
           inputFormat.isInterleaved == outputFormat.isInterleaved {
            let chunkFrames: AVAudioFrameCount = 8_192
            guard let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: chunkFrames) else {
                throw ImportError.unreadableAudio("Could not allocate audio buffer.")
            }
            var framesRead: AVAudioFramePosition = 0
            // `length` is only an estimate for VBR files without a seek header (e.g. many `.mp3`s), so read
            // until the decoder returns no frames instead of stopping at the estimated length.
            while true {
                buffer.frameLength = 0
                do {
                    try inputFile.read(into: buffer, frameCount: chunkFrames)
                } catch {
                    if framesRead >= inputFile.length { break }
                    if isLinearPCM {
                        throw ImportError.truncatedAudio(decodedFrames: framesRead, expectedFrames: inputFile.length)
                    }
                    throw error
                }
                if buffer.frameLength == 0 { break }
                framesRead += AVAudioFramePosition(buffer.frameLength)
                try outputFile.write(from: buffer)
            }
            if isLinearPCM && framesRead < inputFile.length {
                throw ImportError.truncatedAudio(decodedFrames: framesRead, expectedFrames: inputFile.length)
            }
            return
        }

        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw ImportError.unreadableAudio("Unsupported audio format conversion.")
        }
        converter.downmix = true

        let inputChunk: AVAudioFrameCount = 8_192
        let ratio = outputFormat.sampleRate / max(1, inputFormat.sampleRate)
        let outputCapacity = max(1_024, AVAudioFrameCount((Double(inputChunk) * ratio).rounded(.up)) + 128)
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: inputChunk),
              let outBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outputCapacity) else {
            throw ImportError.unreadableAudio("Could not allocate conversion buffers.")
        }

        var inputFramesRead: AVAudioFramePosition = 0
        var sourceReadError: Error?
        var inputReachedEOF = false

        while true {
            var convertError: NSError?
            outBuffer.frameLength = 0
            let status = converter.convert(to: outBuffer, error: &convertError) { _, outStatus in
                if inputReachedEOF {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    inBuffer.frameLength = 0
                    do {
                        try inputFile.read(into: inBuffer, frameCount: inputChunk)
                    } catch {
                        // Reading past the (estimated) end of a VBR file: treat as end of stream.
                        guard inputFramesRead >= inputFile.length else { throw error }
                        inBuffer.frameLength = 0
                    }
                    if inBuffer.frameLength == 0 {
                        inputReachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    inputFramesRead += AVAudioFramePosition(inBuffer.frameLength)
                    outStatus.pointee = .haveData
                    return inBuffer
                } catch {
                    sourceReadError = error
                    inputReachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
            }
            if let sourceReadError {
                if isLinearPCM && inputFramesRead < inputFile.length {
                    throw ImportError.truncatedAudio(decodedFrames: inputFramesRead, expectedFrames: inputFile.length)
                }
                throw ImportError.unreadableAudio(sourceReadError.localizedDescription)
            }
            if let convertError {
                throw ImportError.unreadableAudio(convertError.localizedDescription)
            }
            if outBuffer.frameLength > 0 {
                try outputFile.write(from: outBuffer)
            }
            if status == .endOfStream || status == .error {
                break
            }
        }

        // For uncompressed PCM containers (WAV/AIFF/CAF PCM), `inputFile.length` is exact; reject truncated files.
        if isLinearPCM && inputFramesRead < inputFile.length {
            throw ImportError.truncatedAudio(decodedFrames: inputFramesRead, expectedFrames: inputFile.length)
        }
    }
}
#endif
