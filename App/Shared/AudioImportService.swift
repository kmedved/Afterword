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

        var errorDescription: String? {
            switch self {
            case .unreadableAudio(let detail): return "Could not read media file: \(detail)"
            case .noAudioTrack: return "The selected video does not contain an audio track."
            case .emptyAudio: return "The selected file contains no audio frames."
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
    static func prepareImport(
        from sourceURL: URL,
        device: SourceDevice,
        titleOverride: String? = nil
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
            } else {
                // Convert WAV, MP3, AIFF, FLAC, etc. into standard 24 kHz / 48 kbps mono ADTS `.aac`.
                archiveFilename = AudioCaptureConfiguration.adtsAACFilename
                preparedURL = tempDir.appendingPathComponent(archiveFilename)
                do {
                    try transcodeAudioFileToADTS(sourceURL: sourceURL, destinationURL: preparedURL)
                } catch let importErr as ImportError {
                    // Never fall back past an explicit audio integrity failure (such as a truncated PCM/WAV file).
                    throw importErr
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
                id: UUID(),
                createdAt: Date(),
                sourceDevice: device,
                audioFilename: archiveFilename,
                durationMs: durationMs,
                audioByteCount: byteCount,
                audioSHA256: digest,
                localeIdentifier: Locale.current.identifier,
                endReason: .userStopped,
                title: preferredTitle.isEmpty ? nil : preferredTitle
            )
            return PreparedImport(manifest: manifest, audioURL: preparedURL, tempDirectoryURL: tempDir)
        } catch {
            try? fm.removeItem(at: tempDir)
            throw error
        }
    }

    /// Extracts the first enabled audio track from a video or media container via `AVAssetReader`
    /// and writes 24 kHz / 48 kbps mono ADTS `.aac` with strict error & EOF validation.
    private static func extractAudioTrackToADTS(sourceURL: URL, destinationURL: URL) async throws {
        let asset = AVURLAsset(url: sourceURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else {
            throw ImportError.noAudioTrack
        }

        var chosenTrack = tracks[0]
        for candidate in tracks {
            if (try? await candidate.load(.isEnabled)) == true {
                chosenTrack = candidate
                break
            }
        }

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw ImportError.unreadableAudio(error.localizedDescription)
        }

        let targetSampleRate = AudioCaptureConfiguration.voiceDefault.sampleRateHz
        let pcmOutputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: true,
        ]
        let trackOutput = AVAssetReaderTrackOutput(track: chosenTrack, outputSettings: pcmOutputSettings)
        trackOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(trackOutput) else {
            throw ImportError.unreadableAudio("Cannot decode audio track from video container.")
        }
        reader.add(trackOutput)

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
            throw ImportError.unreadableAudio(reader.error?.localizedDescription ?? "Could not start reading video audio.")
        }

        var totalFramesWritten: Int64 = 0
        var reusableBuffer: AVAudioPCMBuffer?

        while let sampleBuffer = trackOutput.copyNextSampleBuffer() {
            try Task.checkCancellation()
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
            throw ImportError.unreadableAudio(reader.error?.localizedDescription ?? "Video audio extraction failed.")
        default:
            throw ImportError.unreadableAudio("Video audio extraction did not complete cleanly.")
        }

        guard totalFramesWritten > 0 else {
            throw ImportError.emptyAudio
        }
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
            while inputFile.framePosition < inputFile.length {
                buffer.frameLength = 0
                try inputFile.read(into: buffer, frameCount: chunkFrames)
                if buffer.frameLength == 0 { break }
                framesRead += AVAudioFramePosition(buffer.frameLength)
                try outputFile.write(from: buffer)
            }
            if isLinearPCM && framesRead < inputFile.length {
                throw ImportError.unreadableAudio(
                    "Audio file appears truncated (\(framesRead) of \(inputFile.length) frames decoded)."
                )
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
                if inputReachedEOF || inputFile.framePosition >= inputFile.length {
                    inputReachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    inBuffer.frameLength = 0
                    try inputFile.read(into: inBuffer, frameCount: inputChunk)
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
            throw ImportError.unreadableAudio(
                "Audio file appears truncated (\(inputFramesRead) of \(inputFile.length) frames decoded)."
            )
        }
    }
}
#endif
