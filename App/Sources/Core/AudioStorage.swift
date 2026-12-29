import AVFoundation
import Foundation
import Observation

/// Streams 16 kHz mono Float32 samples directly to a temporary CAF file on disk so multi-hour meetings
/// keep constant tiny RAM instead of buffering hundreds of megabytes in memory.
final class DiskAudioStreamWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ca.gth.vokel.diskWriter", qos: .utility)
    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!
    private var file: AVAudioFile?
    let tempURL: URL
    private var frameCount: Int64 = 0

    init(tempURL: URL) throws {
        self.tempURL = tempURL
        try? FileManager.default.removeItem(at: tempURL)
        self.file = try AVAudioFile(
            forWriting: tempURL,
            settings: format.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
    }

    func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        queue.async { [weak self] in
            guard let self, let file = self.file else { return }
            let count = AVAudioFrameCount(samples.count)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: self.format, frameCapacity: count) else { return }
            buffer.frameLength = count
            samples.withUnsafeBufferPointer { ptr in
                if let base = ptr.baseAddress {
                    buffer.floatChannelData![0].update(from: base, count: samples.count)
                }
            }
            if (try? file.write(from: buffer)) != nil {
                self.frameCount += Int64(samples.count)
            }
        }
    }

    func finish() async -> Int64 {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: 0)
                    return
                }
                self.file = nil
                continuation.resume(returning: self.frameCount)
            }
        }
    }
}

/// Manages local on-device M4A (AAC 16 kHz mono) audio recordings associated with DictationRecords.
enum AudioStorage {
    static var recordingsDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let appDir = support.appendingPathComponent("Vokel", isDirectory: true)
        let legacyDir = support.appendingPathComponent("TinyDictate", isDirectory: true)
        if !FileManager.default.fileExists(atPath: appDir.path),
           FileManager.default.fileExists(atPath: legacyDir.path) {
            try? FileManager.default.moveItem(at: legacyDir, to: appDir)
        }
        let dir = appDir.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func fileURL(for filename: String, directory: URL = recordingsDirectory) -> URL {
        directory.appendingPathComponent(filename)
    }

    /// Encodes a disk-backed 16 kHz mono CAF stream into a compact AAC `.m4a` (~360 KB/min) off the main thread.
    static func encodeCAFToM4A(
        cafURL: URL,
        recordID: UUID,
        directory: URL = recordingsDirectory
    ) throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let filename = "\(recordID.uuidString).m4a"
        let destURL = directory.appendingPathComponent(filename)
        let tempURL = directory.appendingPathComponent("\(recordID.uuidString).tmp.m4a")
        try? FileManager.default.removeItem(at: tempURL)

        let reader = try AVAudioFile(forReading: cafURL)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48_000
        ]
        do {
            let writer = try AVAudioFile(
                forWriting: tempURL,
                settings: outputSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            let chunkSize: AVAudioFrameCount = 32_000 // 2 s blocks -> constant ~128 KB RAM even for 2-hour meetings
            guard let buffer = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: chunkSize) else {
                throw NSError(domain: "Vokel", code: 2)
            }
            while reader.framePosition < reader.length {
                buffer.frameLength = 0
                try reader.read(into: buffer, frameCount: chunkSize)
                if buffer.frameLength == 0 { break }
                try writer.write(from: buffer)
            }
        }

        if FileManager.default.fileExists(atPath: destURL.path) {
            try FileManager.default.removeItem(at: destURL)
        }
        try FileManager.default.moveItem(at: tempURL, to: destURL)
        try? FileManager.default.removeItem(at: cafURL)
        return filename
    }

    /// Saves 16 kHz mono Float32 samples to an AAC `.m4a` file (~360 KB/min).
    @discardableResult
    static func saveM4A(
        samples: [Float],
        recordID: UUID,
        appendingToExistingFilename existingFilename: String? = nil,
        directory: URL = recordingsDirectory
    ) throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        var combinedSamples: [Float] = []
        if let existingFilename {
            let existingURL = directory.appendingPathComponent(existingFilename)
            if FileManager.default.fileExists(atPath: existingURL.path),
               let prior = try? readSamples16kMono(from: existingURL) {
                combinedSamples.append(contentsOf: prior)
                combinedSamples.append(contentsOf: repeatElement(Float(0), count: 4000))
            }
        }
        combinedSamples.append(contentsOf: samples)

        let filename = "\(recordID.uuidString).m4a"
        let destURL = directory.appendingPathComponent(filename)
        let tempURL = directory.appendingPathComponent("\(recordID.uuidString).tmp.m4a")
        try? FileManager.default.removeItem(at: tempURL)

        let pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )!

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48_000
        ]

        do {
            let audioFile = try AVAudioFile(
                forWriting: tempURL,
                settings: outputSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            let chunkFrames = 16_000
            var offset = 0
            while offset < combinedSamples.count {
                let count = min(chunkFrames, combinedSamples.count - offset)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(count)) else {
                    break
                }
                buffer.frameLength = AVAudioFrameCount(count)
                combinedSamples.withUnsafeBufferPointer { ptr in
                    buffer.floatChannelData![0].update(from: ptr.baseAddress! + offset, count: count)
                }
                try audioFile.write(from: buffer)
                offset += count
            }
        }

        if FileManager.default.fileExists(atPath: destURL.path) {
            try FileManager.default.removeItem(at: destURL)
        }
        try FileManager.default.moveItem(at: tempURL, to: destURL)
        return filename
    }

    static func readSamples16kMono(from url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )!
        let frameCount = AVAudioFrameCount(file.length)
        guard frameCount > 0 else { return [] }

        let srcFormat = file.processingFormat
        guard let srcBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: frameCount) else { return [] }
        try file.read(into: srcBuffer)

        if srcFormat.sampleRate == 16_000 && srcFormat.channelCount == 1 && srcFormat.commonFormat == .pcmFormatFloat32,
           let ch = srcBuffer.floatChannelData?[0] {
            return Array(UnsafeBufferPointer(start: ch, count: Int(srcBuffer.frameLength)))
        }

        guard let converter = AVAudioConverter(from: srcFormat, to: targetFormat) else { return [] }
        let ratio = 16_000.0 / srcFormat.sampleRate
        let outCap = AVAudioFrameCount(Double(srcBuffer.frameLength) * ratio) + 512
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else { return [] }

        var fed = false
        var err: NSError?
        _ = converter.convert(to: outBuffer, error: &err) { _, status in
            if fed {
                status.pointee = .endOfStream
                return nil
            }
            fed = true
            status.pointee = .haveData
            return srcBuffer
        }
        guard let ch = outBuffer.floatChannelData?[0], outBuffer.frameLength > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: ch, count: Int(outBuffer.frameLength)))
    }

    static func deleteFile(named filename: String?, directory: URL = recordingsDirectory) {
        guard let filename, !filename.isEmpty else { return }
        let url = directory.appendingPathComponent(filename)
        try? FileManager.default.removeItem(at: url)
    }

    static func deleteAllFiles(in directory: URL = recordingsDirectory) {
        guard let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return
        }
        for url in items where url.pathExtension.lowercased() == "m4a" || url.pathExtension.lowercased() == "caf" {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func totalStorageBytes(in directory: URL = recordingsDirectory) -> Int64 {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }
        var total: Int64 = 0
        for url in items where url.pathExtension.lowercased() == "m4a" {
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }
}

/// Full local audio player with play/pause, scrubbing, +/-15 s skip, and marker seek (session off MainActor).
@MainActor
@Observable
final class AudioPlaybackController: NSObject, AVAudioPlayerDelegate {
    private let sessionQueue = DispatchQueue(label: "ca.gth.vokel.playbackSession", qos: .userInitiated)
    private(set) var loadedFilename: String?
    private(set) var isPlaying = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private var player: AVAudioPlayer?
    private var timer: Timer?

    func isPlaying(_ filename: String?) -> Bool {
        guard let filename else { return false }
        return loadedFilename == filename && isPlaying
    }

    func prepareIfNeeded(filename: String) {
        guard loadedFilename != filename else { return }
        let url = AudioStorage.fileURL(for: filename)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        loadedFilename = filename
        currentTime = 0
        isPlaying = false
        player = nil
        sessionQueue.async { [weak self] in
            guard let audioFile = try? AVAudioFile(forReading: url) else { return }
            let sr = audioFile.fileFormat.sampleRate
            let probedDuration = sr > 0 ? Double(audioFile.length) / sr : 0
            Task { @MainActor [weak self] in
                guard let self, self.loadedFilename == filename, self.player == nil else { return }
                self.duration = probedDuration
            }
        }
    }

    func togglePlay(filename: String) {
        if loadedFilename == filename, let existing = player {
            if existing.isPlaying {
                existing.pause()
                isPlaying = false
                stopTimer()
            } else {
                resumeExisting(existing)
            }
            return
        }
        play(filename: filename, from: 0)
    }

    func play(filename: String, from offset: TimeInterval) {
        let clampedOffset = max(0, offset)
        if loadedFilename == filename, let existing = player {
            existing.currentTime = min(clampedOffset, max(0, existing.duration - 0.1))
            currentTime = existing.currentTime
            if !existing.isPlaying {
                resumeExisting(existing)
            }
            return
        }

        stop()
        let url = AudioStorage.fileURL(for: filename)
        guard FileManager.default.fileExists(atPath: url.path) else { return }

        loadedFilename = filename
        isPlaying = true
        sessionQueue.async { [weak self] in
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .spokenAudio, options: [])
                try session.setActive(true)
                let created = try AVAudioPlayer(contentsOf: url)
                created.prepareToPlay()
                if clampedOffset > 0 && clampedOffset < created.duration {
                    created.currentTime = clampedOffset
                }
                Task { @MainActor [weak self] in
                    guard let self, self.loadedFilename == filename else {
                        self?.deactivateSessionAsync()
                        return
                    }
                    created.delegate = self
                    self.duration = created.duration
                    self.currentTime = created.currentTime
                    if created.play() {
                        self.player = created
                        self.isPlaying = true
                        self.startTimer()
                    } else {
                        self.stop()
                    }
                }
            } catch {
                Task { @MainActor [weak self] in
                    self?.stop()
                }
            }
        }
    }

    func seek(to time: TimeInterval) {
        guard let player else {
            currentTime = min(max(0, time), duration)
            return
        }
        let clamped = min(max(0, time), max(0, player.duration - 0.05))
        player.currentTime = clamped
        currentTime = clamped
    }

    func skip(by delta: TimeInterval) {
        seek(to: currentTime + delta)
    }

    func stop() {
        stopTimer()
        player?.stop()
        player = nil
        let wasActive = isPlaying || loadedFilename != nil
        loadedFilename = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        if wasActive {
            deactivateSessionAsync()
        }
    }

    private func resumeExisting(_ existing: AVAudioPlayer) {
        sessionQueue.async { [weak self] in
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [])
            try? AVAudioSession.sharedInstance().setActive(true)
            Task { @MainActor [weak self] in
                guard let self, self.player === existing else { return }
                if existing.play() {
                    self.isPlaying = true
                    self.startTimer()
                }
            }
        }
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let p = self.player else { return }
                self.currentTime = p.currentTime
                self.duration = p.duration
                self.isPlaying = p.isPlaying
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func deactivateSessionAsync() {
        sessionQueue.async {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.stopTimer()
            self.isPlaying = false
            self.currentTime = 0
            self.deactivateSessionAsync()
        }
    }
}
