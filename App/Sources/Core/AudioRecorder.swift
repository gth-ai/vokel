import AVFoundation
import Foundation

enum RecorderError: LocalizedError {
    case permissionDenied
    case formatUnavailable
    case audioSessionFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return L10n.tr("error.mic_denied")
        case .formatUnavailable:
            return L10n.tr("error.audio_format")
        case .audioSessionFailed(let detail):
            return L10n.tr("error.audio_session", detail)
        }
    }
}

/// Captures microphone audio on iOS off the main thread, resamples to 16 kHz mono Float32,
/// emits ~160 ms chunks for real-time ASR, and supports either in-memory buffering (quick dictation)
/// or continuous disk-backed streaming with pause/resume (long meetings).
final class AudioRecorder: @unchecked Sendable {
    private let sessionQueue = DispatchQueue(label: "ca.gth.vokel.audioSession", qos: .userInitiated)
    private var engine = AVAudioEngine()
    private let outFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!
    private var converter: AVAudioConverter?
    private let lock = NSLock()
    private var samples: [Float] = []
    private var streamBuffer: [Float] = []
    private let streamChunkSize = 2560 // 160 ms at 16 kHz
    private var running = false
    private var paused = false
    private var retainInMemory = true
    private var diskWriter: DiskAudioStreamWriter?
    private var smoothedLevel: Float = 0
    private var interruptionObserver: NSObjectProtocol?

    var onLevelUpdate: (@Sendable (Float) -> Void)?
    var onSamplesChunk: (@Sendable ([Float]) -> Void)?
    var onInterruption: (@Sendable () -> Void)?

    deinit {
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    static func ensureMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .undetermined:
            return await AVAudioApplication.requestRecordPermission()
        case .denied:
            return false
        @unknown default:
            return false
        }
    }

    func start(
        preferBuiltInMic: Bool = true,
        retainInMemory: Bool = true,
        diskStreamWriter: DiskAudioStreamWriter? = nil
    ) async throws {
        try await withCheckedThrowingContinuation { continuation in
            sessionQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                do {
                    try self.startSync(
                        preferBuiltInMic: preferBuiltInMic,
                        retainInMemory: retainInMemory,
                        diskStreamWriter: diskStreamWriter
                    )
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func pause() async {
        await withCheckedContinuation { continuation in
            sessionQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                self.pauseSync()
                continuation.resume()
            }
        }
    }

    func resume(preferBuiltInMic: Bool = true) async throws {
        try await withCheckedThrowingContinuation { continuation in
            sessionQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                do {
                    try self.resumeSync(preferBuiltInMic: preferBuiltInMic)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func stop() async -> [Float] {
        await withCheckedContinuation { continuation in
            sessionQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: [])
                    return
                }
                continuation.resume(returning: self.stopSync())
            }
        }
    }

    private func configureAudioSession(preferBuiltInMic: Bool) throws {
        let session = AVAudioSession.sharedInstance()
        do {
            let options: AVAudioSession.CategoryOptions = preferBuiltInMic
                ? [.defaultToSpeaker]
                : [.defaultToSpeaker, .allowBluetoothHFP]
            try session.setCategory(.playAndRecord, mode: .measurement, options: options)
            if preferBuiltInMic,
               let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try? session.setPreferredInput(builtIn)
            } else {
                try? session.setPreferredInput(nil)
            }
            try session.setActive(true, options: [])
        } catch {
            throw RecorderError.audioSessionFailed(error.localizedDescription)
        }
    }

    private func startEngineTap() throws {
        engine = AVAudioEngine()
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0,
              let conv = AVAudioConverter(from: inFormat, to: outFormat) else {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            throw RecorderError.formatUnavailable
        }

        conv.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        conv.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
        converter = conv

        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buffer, _ in
            self?.handle(buffer: buffer, inFormat: inFormat)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            converter = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            throw RecorderError.audioSessionFailed(error.localizedDescription)
        }
    }

    private func startSync(
        preferBuiltInMic: Bool,
        retainInMemory: Bool,
        diskStreamWriter: DiskAudioStreamWriter?
    ) throws {
        guard !running else { return }
        try configureAudioSession(preferBuiltInMic: preferBuiltInMic)

        lock.lock()
        samples.removeAll(keepingCapacity: retainInMemory)
        streamBuffer.removeAll(keepingCapacity: true)
        self.retainInMemory = retainInMemory
        self.diskWriter = diskStreamWriter
        smoothedLevel = 0
        running = true
        paused = false
        lock.unlock()

        installInterruptionObserver()

        do {
            try startEngineTap()
        } catch {
            lock.lock()
            running = false
            paused = false
            self.diskWriter = nil
            lock.unlock()
            throw error
        }
    }

    private func pauseSync() {
        guard running, !paused else { return }
        paused = true
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        converter = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        lock.lock()
        let remaining = streamBuffer
        streamBuffer.removeAll(keepingCapacity: true)
        smoothedLevel = 0
        lock.unlock()
        if !remaining.isEmpty {
            onSamplesChunk?(remaining)
        }
    }

    private func resumeSync(preferBuiltInMic: Bool) throws {
        guard running, paused else { return }
        try configureAudioSession(preferBuiltInMic: preferBuiltInMic)
        try startEngineTap()
        paused = false
    }

    private func installInterruptionObserver() {
        if let existing = interruptionObserver {
            NotificationCenter.default.removeObserver(existing)
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw),
                  type == .began else { return }
            self.onInterruption?()
        }
    }

    private func handle(buffer: AVAudioPCMBuffer, inFormat: AVAudioFormat) {
        guard running, !paused, let conv = converter else { return }
        let ratio = 16_000.0 / inFormat.sampleRate
        let outCap = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 128
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCap) else { return }

        var fed = false
        var conversionError: NSError?
        let status = conv.convert(to: out, error: &conversionError) { _, outStatus in
            if fed {
                outStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return buffer
        }

        if (status == .haveData || status == .inputRanDry),
           let ch = out.floatChannelData?[0], out.frameLength > 0 {
            let n = Int(out.frameLength)
            var sum: Float = 0
            for i in 0..<n {
                let x = ch[i]
                sum += x * x
            }
            let rms = sqrt(sum / Float(max(n, 1)))
            let db = 20 * log10(max(rms, 1e-7))
            let normalized = min(1, max(0, (db + 55) / 45))

            var chunkToEmit: [Float]?
            var diskCopy: [Float]?
            var writerRef: DiskAudioStreamWriter?

            lock.lock()
            let bufPtr = UnsafeBufferPointer(start: ch, count: n)
            if retainInMemory {
                samples.append(contentsOf: bufPtr)
            }
            if let dw = diskWriter {
                writerRef = dw
                diskCopy = Array(bufPtr)
            }
            streamBuffer.append(contentsOf: bufPtr)
            if streamBuffer.count >= streamChunkSize {
                chunkToEmit = streamBuffer
                streamBuffer.removeAll(keepingCapacity: true)
            }
            smoothedLevel = smoothedLevel * 0.35 + normalized * 0.65
            let latest = smoothedLevel
            lock.unlock()

            if let writerRef, let diskCopy {
                writerRef.append(diskCopy)
            }
            onLevelUpdate?(latest)
            if let chunk = chunkToEmit {
                onSamplesChunk?(chunk)
            }
        }
    }

    private func stopSync() -> [Float] {
        guard running else { return [] }
        let wasPaused = paused
        running = false
        paused = false
        if !wasPaused {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            converter = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }

        lock.lock()
        let remaining = streamBuffer
        streamBuffer.removeAll(keepingCapacity: false)
        let captured = samples
        samples.removeAll(keepingCapacity: false)
        diskWriter = nil
        smoothedLevel = 0
        lock.unlock()

        if !remaining.isEmpty {
            onSamplesChunk?(remaining)
        }
        return captured
    }
}
