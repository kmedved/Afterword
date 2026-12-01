#if !os(watchOS)
import AfterwordCore
import AVFAudio
import Foundation

/// Imports external audio files (`.aac`, `.m4a`, `.caf`, `.wav`, `.mp3`, etc.) directly into Afterword
/// so Mac and iPhone can transcribe any existing voice note or audio file without needing a separate app.
enum AudioImportService {
    enum ImportError: LocalizedError {
        case unreadableAudio(String)
        case emptyAudio

        var errorDescription: String? {
            switch self {
            case .unreadableAudio(let detail): return "Could not read audio file: \(detail)"
            case .emptyAudio: return "The selected audio file contains no audio frames."
            }
        }
    }

    struct PreparedImport: Sendable {
        let manifest: RecordingManifest
        let audioURL: URL
        let tempDirectoryURL: URL
    }

    /// Reads an external audio URL (handling security-scoped access), archives directly if already an
    /// allowed container (`.aac`, `.m4a`, `.caf`) or transcodes cleanly into 24 kHz mono ADTS `.aac`.
    static func prepareImport(
        from sourceURL: URL,
        device: SourceDevice
    ) throws -> PreparedImport {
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

            if AudioCaptureConfiguration.allowedExtensions.contains(ext) {
                archiveFilename = "audio.\(ext)"
                preparedURL = tempDir.appendingPathComponent(archiveFilename)
                try fm.copyItem(at: sourceURL, to: preparedURL)
            } else {
                // Convert WAV, MP3, AIFF, FLAC, etc. into standard 24 kHz / 48 kbps mono ADTS `.aac`.
                archiveFilename = AudioCaptureConfiguration.adtsAACFilename
                preparedURL = tempDir.appendingPathComponent(archiveFilename)
                try transcodeToADTS(sourceURL: sourceURL, destinationURL: preparedURL)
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

            let rawTitle = sourceURL.deletingPathExtension().lastPathComponent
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
                title: rawTitle.isEmpty ? nil : rawTitle
            )
            return PreparedImport(manifest: manifest, audioURL: preparedURL, tempDirectoryURL: tempDir)
        } catch {
            try? fm.removeItem(at: tempDir)
            throw error
        }
    }

    private static func transcodeToADTS(sourceURL: URL, destinationURL: URL) throws {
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

        if inputFormat.sampleRate == outputFormat.sampleRate,
           inputFormat.channelCount == outputFormat.channelCount,
           inputFormat.commonFormat == outputFormat.commonFormat,
           inputFormat.isInterleaved == outputFormat.isInterleaved {
            let chunkFrames: AVAudioFrameCount = 8_192
            guard let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: chunkFrames) else {
                throw ImportError.unreadableAudio("Could not allocate audio buffer.")
            }
            while inputFile.framePosition < inputFile.length {
                buffer.frameLength = 0
                try inputFile.read(into: buffer, frameCount: chunkFrames)
                if buffer.frameLength == 0 { break }
                try outputFile.write(from: buffer)
            }
            return
        }

        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw ImportError.unreadableAudio("Unsupported audio format conversion.")
        }

        let inputChunk: AVAudioFrameCount = 8_192
        let ratio = outputFormat.sampleRate / max(1, inputFormat.sampleRate)
        let outputCapacity = max(1_024, AVAudioFrameCount((Double(inputChunk) * ratio).rounded(.up)) + 128)
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: inputChunk),
              let outBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outputCapacity) else {
            throw ImportError.unreadableAudio("Could not allocate conversion buffers.")
        }

        let isLinearPCM = inputFile.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM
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
