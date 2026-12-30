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
    private var standbyMode = false
    private var standbyCapturing = false
    private var standbyCaptureGeneration: UInt64 = 0
    private var preferBuiltInMicCurrent = true
    private var retainInMemory = true
    private var diskWriter: DiskAudioStreamWriter?
    private var smoothedLevel: Float = 0
    private var totalCapturedFrames: Int64 = 0
    private var lastFrameTimestamp: CFAbsoluteTime = 0
    private var interruptionObserver: NSObjectProtocol?
    private var configChangeObserver: NSObjectProtocol?
    private var mediaResetObserver: NSObjectProtocol?
    private var watchdogTimer: DispatchSourceTimer?

    var onLevelUpdate: (@Sendable (Float) -> Void)?
    var onSamplesChunk: (@Sendable ([Float]) -> Void)?
    var onStandbySamplesChunk: (@Sendable ([Float], UInt64) -> Void)?
    var onInterruption: (@Sendable () -> Void)?
    var onInterruptionEnded: (@Sendable (Bool) -> Void)?
    var onCaptureFailure: (@Sendable (String) -> Void)?
    var onCaptureStalled: (@Sendable () -> Void)?

    var capturedDurationSeconds: Double {
        lock.lock()
        let frames = totalCapturedFrames
        lock.unlock()
        return Double(frames) / 16_000.0
    }

    var isStandbyActive: Bool {
        lock.lock()
        let active = running && standbyMode && !paused && engine.isRunning
        lock.unlock()
        return active
    }

    deinit {
        removeObservers()
        stopWatchdog()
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

    /// Starts a near-zero-CPU background audio standby tap (used by KeyboardSessionServer) so
    /// keyboard-initiated dictations begin in <10 ms without leaving the user's current app.
    func startStandby(preferBuiltInMic: Bool = true) async throws {
        try await withCheckedThrowingContinuation { continuation in
            sessionQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                do {
                    try self.startStandbySync(preferBuiltInMic: preferBuiltInMic)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    @discardableResult
    func beginStandbyCapture() -> UInt64 {
        lock.lock()
        standbyCaptureGeneration &+= 1
        let gen = standbyCaptureGeneration
        samples.removeAll(keepingCapacity: true)
        streamBuffer.removeAll(keepingCapacity: true)
        totalCapturedFrames = 0
        smoothedLevel = 0
        standbyCapturing = true
        lock.unlock()
        return gen
    }

    /// Ends active standby capture synchronously and returns BOTH all captured samples AND any
    /// residual <160 ms streaming chunk so the caller can feed it synchronously before closing the stream.
    func endStandbyCapture() -> (samples: [Float], trailingChunk: [Float]) {
        lock.lock()
        standbyCapturing = false
        standbyCaptureGeneration &+= 1
        let remaining = streamBuffer
        streamBuffer.removeAll(keepingCapacity: true)
        let captured = samples
        samples.removeAll(keepingCapacity: true)
        smoothedLevel = 0
        lock.unlock()
        return (captured, remaining)
    }

    /// Discards any in-progress standby capture immediately and releases sample memory.
    func cancelStandbyCapture() {
        lock.lock()
        standbyCapturing = false
        standbyCaptureGeneration &+= 1
        streamBuffer.removeAll(keepingCapacity: false)
        samples.removeAll(keepingCapacity: false)
        smoothedLevel = 0
        lock.unlock()
    }

    func stopStandby() async {
        _ = await stop()
    }

    private func configureAudioSession(preferBuiltInMic: Bool, mixWithOthers: Bool = false) throws {
        let session = AVAudioSession.sharedInstance()
        do {
            var options: AVAudioSession.CategoryOptions = preferBuiltInMic
                ? [.defaultToSpeaker]
                : [.defaultToSpeaker, .allowBluetoothHFP]
            if mixWithOthers {
                options.insert(.mixWithOthers)
            }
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

        conv.sampleRateConverterQuality = AVAudioQuality.high.rawValue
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
        installEngineConfigObserver()
    }

    private func startSync(
        preferBuiltInMic: Bool,
        retainInMemory: Bool,
        diskStreamWriter: DiskAudioStreamWriter?
    ) throws {
        guard !running else { return }
        self.preferBuiltInMicCurrent = preferBuiltInMic
        try configureAudioSession(preferBuiltInMic: preferBuiltInMic, mixWithOthers: false)

        lock.lock()
        samples.removeAll(keepingCapacity: retainInMemory)
        streamBuffer.removeAll(keepingCapacity: true)
        self.retainInMemory = retainInMemory
        self.diskWriter = diskStreamWriter
        self.totalCapturedFrames = 0
        self.lastFrameTimestamp = CFAbsoluteTimeGetCurrent()
        smoothedLevel = 0
        running = true
        paused = false
        standbyMode = false
        standbyCapturing = true
        lock.unlock()

        installSessionObservers()

        do {
            try startEngineTap()
            startWatchdog()
        } catch {
            removeObservers()
            stopWatchdog()
            lock.lock()
            running = false
            paused = false
            standbyMode = false
            standbyCapturing = false
            self.diskWriter = nil
            lock.unlock()
            throw error
        }
    }

    private func startStandbySync(preferBuiltInMic: Bool) throws {
        if running && standbyMode && !paused && engine.isRunning {
            return
        }
        if running {
            _ = stopSync()
        }
        self.preferBuiltInMicCurrent = preferBuiltInMic
        try configureAudioSession(preferBuiltInMic: preferBuiltInMic, mixWithOthers: true)

        lock.lock()
        samples.removeAll(keepingCapacity: true)
        streamBuffer.removeAll(keepingCapacity: true)
        retainInMemory = true
        diskWriter = nil
        totalCapturedFrames = 0
        lastFrameTimestamp = CFAbsoluteTimeGetCurrent()
        smoothedLevel = 0
        running = true
        paused = false
        standbyMode = true
        standbyCapturing = false
        lock.unlock()

        installSessionObservers()

        do {
            try startEngineTap()
            startWatchdog()
        } catch {
            removeObservers()
            stopWatchdog()
            lock.lock()
            running = false
            paused = false
            standbyMode = false
            standbyCapturing = false
            lock.unlock()
            throw error
        }
    }

    private func pauseSync() {
        guard running, !paused else { return }
        paused = true
        stopWatchdog()
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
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
        self.preferBuiltInMicCurrent = preferBuiltInMic
        try configureAudioSession(preferBuiltInMic: preferBuiltInMic, mixWithOthers: false)
        try startEngineTap()
        lock.lock()
        lastFrameTimestamp = CFAbsoluteTimeGetCurrent()
        lock.unlock()
        paused = false
        startWatchdog()
    }

    private func installSessionObservers() {
        removeObservers()
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                self.onInterruption?()
            case .ended:
                let optRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optRaw).contains(.shouldResume)
                self.onInterruptionEnded?(shouldResume)
            @unknown default:
                break
            }
        }

        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] _ in
            self?.recoverFromRouteOrMediaReset()
        }
    }

    private func installEngineConfigObserver() {
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.recoverFromRouteOrMediaReset()
        }
    }

    private func removeObservers() {
        if let obs = interruptionObserver {
            NotificationCenter.default.removeObserver(obs)
            interruptionObserver = nil
        }
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
        if let obs = mediaResetObserver {
            NotificationCenter.default.removeObserver(obs)
            mediaResetObserver = nil
        }
    }

    /// Rebuilds the AVAudioEngine tap seamlessly when Bluetooth/AirPods/CarPlay routes change or media services reset.
    private func recoverFromRouteOrMediaReset() {
        sessionQueue.async { [weak self] in
            guard let self, self.running, !self.paused else { return }
            self.engine.inputNode.removeTap(onBus: 0)
            self.engine.stop()
            self.converter = nil
            do {
                try self.configureAudioSession(preferBuiltInMic: self.preferBuiltInMicCurrent, mixWithOthers: self.standbyMode)
                try self.startEngineTap()
                self.lock.lock()
                self.lastFrameTimestamp = CFAbsoluteTimeGetCurrent()
                self.lock.unlock()
            } catch {
                self.onCaptureFailure?(error.localizedDescription)
            }
        }
    }

    private func startWatchdog() {
        stopWatchdog()
        let timer = DispatchSource.makeTimerSource(queue: sessionQueue)
        timer.schedule(deadline: .now() + 2.5, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            guard let self, self.running, !self.paused else { return }
            self.lock.lock()
            let elapsedSinceFrame = CFAbsoluteTimeGetCurrent() - self.lastFrameTimestamp
            self.lock.unlock()
            if elapsedSinceFrame > 2.5 {
                self.onCaptureStalled?()
                self.recoverFromRouteOrMediaReset()
            }
        }
        watchdogTimer = timer
        timer.resume()
    }

    private func stopWatchdog() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
    }

    private func handle(buffer: AVAudioPCMBuffer, inFormat: AVAudioFormat) {
        guard running, !paused, let conv = converter else { return }

        // In warm keyboard standby (between dictations), keep the audio engine alive with near-zero CPU.
        lock.lock()
        let isStandby = standbyMode
        let isStandbyIdle = isStandby && !standbyCapturing
        let captureGen = standbyCaptureGeneration
        if isStandbyIdle {
            lastFrameTimestamp = CFAbsoluteTimeGetCurrent()
        }
        lock.unlock()
        if isStandbyIdle { return }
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
            if isStandby && (!standbyCapturing || standbyCaptureGeneration != captureGen) {
                lock.unlock()
                return
            }
            totalCapturedFrames += Int64(n)
            lastFrameTimestamp = CFAbsoluteTimeGetCurrent()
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
                if isStandby {
                    onStandbySamplesChunk?(chunk, captureGen)
                } else {
                    onSamplesChunk?(chunk)
                }
            }
        }
    }

    private func stopSync() -> [Float] {
        guard running else { return [] }
        let wasPaused = paused
        running = false
        paused = false
        standbyMode = false
        standbyCapturing = false
        stopWatchdog()
        removeObservers()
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
