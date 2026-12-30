import AVFoundation
import Foundation
import Observation

/// Pure selection helper picking the highest-quality on-device Apple voice (Premium > Enhanced > Default)
/// for a 2-letter language code while honoring the user's regional variant (e.g. fr-CA, en-CA) and excluding novelty voices.
enum SpeechVoiceSelector {
    static func preferredLocaleIdentifier(
        for languageCode: String,
        userPreferredLanguages: [String] = Locale.preferredLanguages
    ) -> String {
        let base = normalizedBaseCode(languageCode)
        for preferred in userPreferredLanguages {
            let normalized = preferred.replacingOccurrences(of: "_", with: "-")
            let parts = normalized.split(separator: "-")
            if parts.first?.lowercased() == base, parts.count >= 2 {
                return "\(base)-\(parts[1].uppercased())"
            }
        }
        return defaultLocaleIdentifier(forBaseCode: base)
    }

    static func defaultLocaleIdentifier(forBaseCode base: String) -> String {
        switch base {
        case "fr": return "fr-FR"
        case "en": return "en-US"
        case "es": return "es-ES"
        case "de": return "de-DE"
        case "it": return "it-IT"
        case "pt": return "pt-BR"
        default: return base
        }
    }

    static func normalizedBaseCode(_ code: String) -> String {
        let cleaned = code.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()
        return cleaned.split(separator: "-").first.map(String.init) ?? "en"
    }

    static func bestVoice(
        for languageCode: String,
        availableVoices: [AVSpeechSynthesisVoice] = AVSpeechSynthesisVoice.speechVoices(),
        userPreferredLanguages: [String] = Locale.preferredLanguages
    ) -> AVSpeechSynthesisVoice? {
        let base = normalizedBaseCode(languageCode)
        let preferredLocale = preferredLocaleIdentifier(for: base, userPreferredLanguages: userPreferredLanguages).lowercased()
        let fallbackDefault = defaultLocaleIdentifier(forBaseCode: base).lowercased()

        let matching = availableVoices.filter { voice in
            let vLang = voice.language.lowercased()
            return vLang == base || vLang.hasPrefix(base + "-")
        }

        if let best = matching.max(by: { lhs, rhs in
            voiceScore(lhs, preferredLocale: preferredLocale, defaultLocale: fallbackDefault)
                < voiceScore(rhs, preferredLocale: preferredLocale, defaultLocale: fallbackDefault)
        }) {
            return best
        }

        return AVSpeechSynthesisVoice(language: preferredLocaleIdentifier(for: base, userPreferredLanguages: userPreferredLanguages))
            ?? AVSpeechSynthesisVoice(language: defaultLocaleIdentifier(forBaseCode: base))
    }

    static func voiceScore(
        _ voice: AVSpeechSynthesisVoice,
        preferredLocale: String,
        defaultLocale: String
    ) -> Int {
        var score = 0
        switch voice.quality {
        case .premium:
            score += 300
        case .enhanced:
            score += 200
        case .default:
            score += 100
        @unknown default:
            score += 100
        }
        if voice.voiceTraits.contains(.isNoveltyVoice) {
            score -= 1000
        }
        let lang = voice.language.lowercased()
        if lang == preferredLocale {
            score += 30
        } else if lang == defaultLocale {
            score += 10
        }
        return score
    }
}

/// Splits long transcripts or summaries into clean sentence-aligned chunks for smooth AVSpeechSynthesizer queuing.
enum SpeechReadoutChunker {
    static func split(_ text: String, maxCharacters: Int = 600) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let limit = max(80, maxCharacters)
        guard trimmed.count > limit else { return [trimmed] }

        let paragraphs = trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var chunks: [String] = []
        for para in paragraphs {
            if para.count <= limit {
                chunks.append(para)
                continue
            }
            var buffer = ""
            let words = para.split(whereSeparator: \.isWhitespace).map(String.init)
            for word in words {
                if buffer.isEmpty {
                    buffer = word
                } else if buffer.count + 1 + word.count <= limit {
                    buffer += " " + word
                    if ".?!…".contains(word.last ?? " ") && buffer.count >= limit * 2 / 3 {
                        chunks.append(buffer)
                        buffer = ""
                    }
                } else {
                    chunks.append(buffer)
                    buffer = word
                }
            }
            if !buffer.isEmpty {
                chunks.append(buffer)
            }
        }
        return chunks
    }
}

@MainActor
protocol SpeechSynthesizerDriver: AnyObject {
    var onUtteranceFinished: (@MainActor (ObjectIdentifier) -> Void)? { get set }
    var onUtteranceCancelled: (@MainActor (ObjectIdentifier) -> Void)? { get set }
    func speak(_ utterance: AVSpeechUtterance)
    func stopImmediate()
}

@MainActor
final class SystemSpeechSynthesizerDriver: NSObject, SpeechSynthesizerDriver, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    var onUtteranceFinished: (@MainActor (ObjectIdentifier) -> Void)?
    var onUtteranceCancelled: (@MainActor (ObjectIdentifier) -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ utterance: AVSpeechUtterance) {
        synthesizer.speak(utterance)
    }

    func stopImmediate() {
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let key = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            self?.onUtteranceFinished?(key)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let key = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            self?.onUtteranceCancelled?(key)
        }
    }
}

/// 100% on-device offline voice readout powered by Apple AVSpeechSynthesizer across all 6 Vokel languages.
/// Coordinates audio sessions off MainActor and guards delegate callbacks with monotonic generations so rapid
/// switches or cancellations never clobber a newly started speech session.
@MainActor
@Observable
final class SpeechReadoutController {
    private let sessionQueue = DispatchQueue(label: "ca.gth.vokel.speechReadoutSession", qos: .userInitiated)
    private let driver: any SpeechSynthesizerDriver
    private let manageAudioSession: Bool

    private(set) var isSpeaking = false
    private(set) var activeSourceID: String?

    var onWillStartSpeaking: (() -> Void)?

    private var speechGeneration: UInt64 = 0
    private var utteranceGenerations: [ObjectIdentifier: UInt64] = [:]
    private var remainingUtterances = 0

    init(
        driver: (any SpeechSynthesizerDriver)? = nil,
        manageAudioSession: Bool = true
    ) {
        let resolvedDriver = driver ?? SystemSpeechSynthesizerDriver()
        self.driver = resolvedDriver
        self.manageAudioSession = manageAudioSession

        resolvedDriver.onUtteranceFinished = { [weak self] key in
            self?.handleUtteranceCompleted(key: key)
        }
        resolvedDriver.onUtteranceCancelled = { [weak self] key in
            self?.handleUtteranceCompleted(key: key)
        }
    }

    func isSpeaking(sourceID: String) -> Bool {
        isSpeaking && activeSourceID == sourceID
    }

    func toggleSpeak(
        text: String,
        languageCode: String,
        sourceID: String,
        rate: Float = SpeechRatePreset.normal.rateValue
    ) {
        if isSpeaking(sourceID: sourceID) {
            stop()
            return
        }
        speak(text: text, languageCode: languageCode, sourceID: sourceID, rate: rate)
    }

    func speak(
        text: String,
        languageCode: String,
        sourceID: String,
        rate: Float = SpeechRatePreset.normal.rateValue
    ) {
        let chunks = SpeechReadoutChunker.split(text)
        guard !chunks.isEmpty else {
            stop()
            return
        }

        onWillStartSpeaking?()

        speechGeneration &+= 1
        let gen = speechGeneration
        driver.stopImmediate()
        utteranceGenerations.removeAll(keepingCapacity: true)
        activeSourceID = sourceID
        isSpeaking = true
        remainingUtterances = chunks.count

        let voice = SpeechVoiceSelector.bestVoice(for: languageCode)
        let clampedRate = min(max(rate, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)

        let enqueueUtterances: @MainActor () -> Void = { [weak self] in
            guard let self, self.speechGeneration == gen else { return }
            for chunk in chunks {
                let utterance = AVSpeechUtterance(string: chunk)
                utterance.voice = voice
                utterance.rate = clampedRate
                utterance.pitchMultiplier = 1.0
                utterance.postUtteranceDelay = 0.08
                self.utteranceGenerations[ObjectIdentifier(utterance)] = gen
                self.driver.speak(utterance)
            }
        }

        if manageAudioSession {
            sessionQueue.async {
                let session = AVAudioSession.sharedInstance()
                try? session.setCategory(.playback, mode: .spokenAudio, options: [])
                try? session.setActive(true)
                Task { @MainActor in
                    enqueueUtterances()
                }
            }
        } else {
            enqueueUtterances()
        }
    }

    func stop() {
        let wasActive = isSpeaking || activeSourceID != nil
        speechGeneration &+= 1
        driver.stopImmediate()
        utteranceGenerations.removeAll(keepingCapacity: false)
        remainingUtterances = 0
        isSpeaking = false
        activeSourceID = nil
        if wasActive && manageAudioSession {
            deactivateAudioSessionAsync()
        }
    }

    private func handleUtteranceCompleted(key: ObjectIdentifier) {
        guard let gen = utteranceGenerations.removeValue(forKey: key) else { return }
        guard gen == speechGeneration else { return }
        remainingUtterances = max(0, remainingUtterances - 1)
        if remainingUtterances == 0 {
            isSpeaking = false
            activeSourceID = nil
            if manageAudioSession {
                deactivateAudioSessionAsync()
            }
        }
    }

    private func deactivateAudioSessionAsync() {
        sessionQueue.async {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}
