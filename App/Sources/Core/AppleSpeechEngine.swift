import AVFoundation
import Foundation
import Speech

@available(iOS 26.0, *)
enum AppleSpeechEngine {
    enum Failure: LocalizedError {
        case unavailable
        case missingAsset
        case conversion

        var errorDescription: String? {
            switch self {
            case .unavailable:
                return L10n.tr("error.apple_speech.unavailable")
            case .missingAsset:
                return L10n.tr("error.apple_speech.missing_asset")
            case .conversion:
                return L10n.tr("error.apple_speech.conversion")
            }
        }
    }

    static func preferredLocale(for languageCode: String, in locales: [Locale]) -> Locale? {
        let choices = locales.filter { $0.language.languageCode?.identifier.lowercased() == languageCode.lowercased() }
        return choices.first { $0.region == Locale.current.region }
            ?? choices.first { $0.identifier == "fr_CA" || $0.identifier == "fr_FR" || $0.identifier == "en_US" }
            ?? choices.sorted { $0.identifier < $1.identifier }.first
    }

    static func installedLocale(for languageCode: String) async -> Locale? {
        guard SpeechTranscriber.isAvailable else { return nil }
        return preferredLocale(for: languageCode, in: await SpeechTranscriber.installedLocales)
    }

    static func downloadableLocale(for languageCode: String) async -> Locale? {
        guard SpeechTranscriber.isAvailable else { return nil }
        return preferredLocale(for: languageCode, in: await SpeechTranscriber.supportedLocales)
    }

    static func installAsset(for languageCode: String) async throws -> Locale {
        guard let locale = await downloadableLocale(for: languageCode) else {
            throw Failure.unavailable
        }
        let module = SpeechTranscriber(locale: locale, preset: .transcription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            try await request.downloadAndInstall()
        }
        return locale
    }

    static func transcribe(_ samples: [Float], languageCode: String, terms: [String]) async throws -> String {
        guard let locale = await installedLocale(for: languageCode) else {
            throw Failure.missingAsset
        }
        let module = SpeechTranscriber(locale: locale, preset: .transcription)
        let analyzer = SpeechAnalyzer(modules: [module])
        if !terms.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = terms
            try await analyzer.setContext(context)
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]),
              let source = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let converter = AVAudioConverter(from: source, to: format) else {
            throw Failure.conversion
        }

        let input = AsyncStream.makeStream(of: AnalyzerInput.self)
        let reader = Task {
            var text = ""
            for try await result in module.results {
                if result.isFinal {
                    let segment = String(result.text.characters)
                    if text.last?.isWhitespace == false, segment.first?.isLetter == true {
                        text += " "
                    }
                    text += segment
                }
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        defer { reader.cancel() }

        let feeder = Task {
            defer { input.continuation.finish() }
            for offset in stride(from: 0, to: samples.count, by: 16_000) {
                try Task.checkCancellation()
                let count = min(16_000, samples.count - offset)
                guard let pcm = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(count)),
                      let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate) + 256)
                else { throw Failure.conversion }
                pcm.frameLength = AVAudioFrameCount(count)
                samples.withUnsafeBufferPointer {
                    pcm.floatChannelData![0].update(from: $0.baseAddress! + offset, count: count)
                }
                var supplied = false
                var error: NSError?
                let status = converter.convert(to: output, error: &error) { _, flag in
                    if supplied {
                        flag.pointee = offset + count == samples.count ? .endOfStream : .noDataNow
                        return nil
                    }
                    supplied = true
                    flag.pointee = .haveData
                    return pcm
                }
                guard status != .error else { throw Failure.conversion }
                if output.frameLength > 0 {
                    input.continuation.yield(AnalyzerInput(buffer: output))
                }
            }
        }
        defer { feeder.cancel() }

        do {
            _ = try await analyzer.analyzeSequence(input.stream)
            try await feeder.value
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            return try await reader.value
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }
}

/// Live progressive transcription session using iOS 26+ SpeechTranscriber (.progressiveTranscription).
@available(iOS 26.0, *)
actor AppleSpeechLiveSession {
    private let analyzer: SpeechAnalyzer
    private let sourceFormat: AVAudioFormat
    private let targetFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let inputContinuation: AsyncStream<AnalyzerInput>.Continuation
    private let readerTask: Task<String, Error>
    private let analyzerTask: Task<Void, Error>
    private let languageCode: String
    private var finished = false

    private init(
        analyzer: SpeechAnalyzer,
        sourceFormat: AVAudioFormat,
        targetFormat: AVAudioFormat,
        converter: AVAudioConverter,
        inputContinuation: AsyncStream<AnalyzerInput>.Continuation,
        readerTask: Task<String, Error>,
        analyzerTask: Task<Void, Error>,
        languageCode: String
    ) {
        self.analyzer = analyzer
        self.sourceFormat = sourceFormat
        self.targetFormat = targetFormat
        self.converter = converter
        self.inputContinuation = inputContinuation
        self.readerTask = readerTask
        self.analyzerTask = analyzerTask
        self.languageCode = languageCode
    }

    static func start(
        languageCode: String,
        terms: [String],
        onUpdate: @escaping @Sendable (LiveTranscriptUpdate) -> Void
    ) async throws -> AppleSpeechLiveSession {
        guard let locale = await AppleSpeechEngine.installedLocale(for: languageCode) else {
            throw AppleSpeechEngine.Failure.missingAsset
        }
        let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        let analyzer = SpeechAnalyzer(modules: [module])
        if !terms.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = terms
            try await analyzer.setContext(context)
        }
        guard let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]),
              let sourceFormat = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw AppleSpeechEngine.Failure.conversion
        }

        let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let code = languageCode.lowercased()

        let readerTask = Task<String, Error> {
            var committed = ""
            var partial = ""
            for try await result in module.results {
                let segment = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if result.isFinal {
                    if !segment.isEmpty {
                        if !committed.isEmpty { committed += " " }
                        committed += segment
                    }
                    partial = ""
                    onUpdate(LiveTranscriptUpdate(
                        committedText: committed,
                        partialText: "",
                        resolvedLanguage: code,
                        didRefineCommit: true
                    ))
                } else {
                    partial = segment
                    onUpdate(LiveTranscriptUpdate(
                        committedText: committed,
                        partialText: partial,
                        resolvedLanguage: code,
                        didRefineCommit: false
                    ))
                }
            }
            if committed.isEmpty { return partial }
            if partial.isEmpty { return committed }
            return committed + " " + partial
        }

        let analyzerTask = Task<Void, Error> {
            _ = try await analyzer.analyzeSequence(stream)
        }

        return AppleSpeechLiveSession(
            analyzer: analyzer,
            sourceFormat: sourceFormat,
            targetFormat: targetFormat,
            converter: converter,
            inputContinuation: continuation,
            readerTask: readerTask,
            analyzerTask: analyzerTask,
            languageCode: code
        )
    }

    func push(_ samples: [Float]) {
        guard !finished, !samples.isEmpty else { return }
        let count = samples.count
        let ratio = targetFormat.sampleRate / 16_000.0
        let outCap = AVAudioFrameCount(Double(count) * ratio) + 256
        guard let pcm = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(count)),
              let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else { return }
        pcm.frameLength = AVAudioFrameCount(count)
        samples.withUnsafeBufferPointer {
            pcm.floatChannelData![0].update(from: $0.baseAddress!, count: count)
        }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, flag in
            if supplied {
                flag.pointee = .noDataNow
                return nil
            }
            supplied = true
            flag.pointee = .haveData
            return pcm
        }
        if status != .error, out.frameLength > 0 {
            inputContinuation.yield(AnalyzerInput(buffer: out))
        }
    }

    func finish() async throws -> String {
        guard !finished else { return "" }
        finished = true
        inputContinuation.finish()
        try await analyzerTask.value
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return try await readerTask.value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func cancel() async {
        guard !finished else { return }
        finished = true
        inputContinuation.finish()
        readerTask.cancel()
        analyzerTask.cancel()
        await analyzer.cancelAndFinishNow()
    }
}
