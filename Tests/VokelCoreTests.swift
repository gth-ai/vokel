import AVFoundation
import Network
import XCTest
@testable import Vokel

final class VokelCoreTests: XCTestCase {

    // MARK: - Continuation

    func testContinuationJoinsOpenFrenchClauseInLowercase() {
        var c = Continuation()
        c.record(revision: 1, inserted: "Je prépare la présentation")
        let joined = c.join(revision: 1, next: "Parce que la réunion commence bientôt.")
        XCTAssertEqual(joined, " parce que la réunion commence bientôt.")
    }

    func testContinuationCapitalizesAfterSentenceEnd() {
        var c = Continuation()
        c.record(revision: 1, inserted: "Première phrase terminée.")
        let joined = c.join(revision: 1, next: "deuxième phrase.")
        XCTAssertEqual(joined, " Deuxième phrase.")
    }

    func testContinuationPreservesAcronymAndStopsOnRevisionChange() {
        var c = Continuation()
        c.record(revision: 1, inserted: "Nous parlons de")
        XCTAssertEqual(c.join(revision: 1, next: "ONU aujourd'hui"), " ONU aujourd'hui")
        XCTAssertNil(c.join(revision: 2, next: "suite"))
    }

    // MARK: - VocabularyStore

    func testVocabularyChangesExtractsReplacementAndSkipsSecretsAndNumbers() {
        let changes = VocabularyStore.changes(
            original: "Je travaille chez acadie intelligent à Moncton",
            edited: "Je travaille chez Acadie Intelligent à Moncton"
        )
        XCTAssertEqual(changes.map(\.term), ["Acadie Intelligent"])

        let secretChanges = VocabularyStore.changes(
            original: "mon mot de passe est alpha",
            edited: "mon mot de passe est beta"
        )
        XCTAssertTrue(secretChanges.isEmpty)

        let numberChanges = VocabularyStore.changes(
            original: "il reste deux pommes",
            edited: "il reste trois pommes"
        )
        XCTAssertTrue(numberChanges.isEmpty)
    }

    func testVocabularyManualPriorityAndThreshold() throws {
        let suite = UserDefaults(suiteName: "ca.gth.vokel.tests.\(UUID().uuidString)")!
        let store = VocabularyStore(defaults: suite)
        try store.addManual("Vokel")
        store.record("Moncton", source: "mountain")
        store.record("Moncton", source: "mountain")
        XCTAssertEqual(store.hints(for: "fr"), ["Vokel"])

        store.record("Moncton", source: "mountain")
        XCTAssertEqual(store.hints(for: "fr"), ["Vokel", "Moncton"])
    }

    // MARK: - HistoryStore

    func testHistoryStorePersistsAndUpdates() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("td-history-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = HistoryStore(fileURL: tmp)
        let rec = DictationRecord(
            text: "Test initial",
            languageCode: "fr",
            engineUsed: "TinyASR",
            audioDurationSeconds: 1.5,
            processingSeconds: 0.08
        )
        store.append(rec)
        store.update(id: rec.id, text: "Test corrigé")

        let reloaded = HistoryStore(fileURL: tmp)
        XCTAssertEqual(reloaded.records.count, 1)
        XCTAssertEqual(reloaded.records.first?.text, "Test corrigé")
    }

    // MARK: - End-to-End TinyASR + TinyLID on real synthesized speech

    private func loadFixtureSamples(_ name: String) throws -> [Float] {
        let bundle = Bundle(for: Self.self)
        guard let url = bundle.url(forResource: name, withExtension: "f32le", subdirectory: "Fixtures") else {
            XCTFail("Missing fixture \(name).f32le")
            return []
        }
        let data = try Data(contentsOf: url)
        return data.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self))
        }
    }

    func testTinyASRTranscribesEnglishAndAutoDetectsLanguage() async throws {
        let samples = try loadFixtureSamples("test_en")
        XCTAssertGreaterThan(samples.count, 8000)

        let engine = TinyASREngine()
        let result = try await engine.transcribe(
            samples: samples,
            language: .auto,
            autoFallbackCode: "fr",
            vocabulary: ["iPhone"]
        )
        XCTAssertEqual(result.resolvedLanguage, "en")
        let lower = result.text.lowercased()
        XCTAssertTrue(lower.contains("hello"), "Expected 'hello' in: \(result.text)")
        XCTAssertTrue(lower.contains("dictation"), "Expected 'dictation' in: \(result.text)")
    }

    func testTinyASRTranscribesFrenchAndAutoDetectsLanguage() async throws {
        let samples = try loadFixtureSamples("test_fr")
        XCTAssertGreaterThan(samples.count, 8000)

        let engine = TinyASREngine()
        let result = try await engine.transcribe(
            samples: samples,
            language: .auto,
            autoFallbackCode: "en",
            vocabulary: ["iPhone"]
        )
        XCTAssertEqual(result.resolvedLanguage, "fr")
        let lower = result.text.lowercased()
        XCTAssertTrue(lower.contains("bonjour"), "Expected 'bonjour' in: \(result.text)")
        XCTAssertTrue(lower.contains("test"), "Expected 'test' in: \(result.text)")
    }

    func testInfoPlistDeclaresBackgroundAudioMode() {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        XCTAssertTrue(modes.contains("audio"), "UIBackgroundModes must contain 'audio' to keep recording while locked")
    }

    func testTinyASRChunkedLongRecordingTranscribesMultiChunkAudio() async throws {
        let fr = try loadFixtureSamples("test_fr")
        let pause = [Float](repeating: 0, count: 24_000) // 1.5 s silence
        // > 10 s total so it crosses multiple 5-second streaming chunks in TinyASRBridge
        let longClip = fr + pause + fr + pause + fr
        XCTAssertGreaterThan(longClip.count, 160_000)

        let engine = TinyASREngine()
        let result = try await engine.transcribe(samples: longClip, language: .fr)
        let occurrences = result.text.lowercased().components(separatedBy: "bonjour").count - 1
        XCTAssertGreaterThanOrEqual(occurrences, 3, "Expected 3 segments in chunked long decode, got: \(result.text)")
    }

    // MARK: - Real-time Streaming & Continuous Refinement

    func testSessionEventsJSONHandlesPartialCommitAndReplaceParagraphs() {
        var committed: [String] = []
        var open: [String] = []
        var tail: [String] = []

        let partialJSON = #"[{"type":"partial","open":[{"text":"Bonjour"}],"tail":[{"text":"tout"}]}]"#
        XCTAssertFalse(TinyASRFormatter.applySessionEventsJSON(partialJSON, committed: &committed, open: &open, tail: &tail))
        XCTAssertEqual(TinyASRFormatter.format(pieces: open + tail, languageCode: "fr"), "Bonjour tout")

        let commitJSON = #"[{"type":"commit","words":[{"text":"Bonjour,"},{"text":"tout"},{"text":"le"},{"text":"monde."}]}]"#
        XCTAssertTrue(TinyASRFormatter.applySessionEventsJSON(commitJSON, committed: &committed, open: &open, tail: &tail))
        XCTAssertEqual(TinyASRFormatter.format(pieces: committed, languageCode: "fr"), "Bonjour, tout le monde.")

        let replaceJSON = #"[{"type":"replace","words":[{"text":"Bonjour."},{"text":"\n\n","join":true},{"text":"Suite."}]}]"#
        XCTAssertTrue(TinyASRFormatter.applySessionEventsJSON(replaceJSON, committed: &committed, open: &open, tail: &tail))
        XCTAssertEqual(TinyASRFormatter.format(pieces: committed, languageCode: "fr"), "Bonjour.\n\nSuite.")
        XCTAssertTrue(open.isEmpty && tail.isEmpty)
    }

    func testTinyASRLiveStreamingEmitsPartialsAndContinuousRefinement() async throws {
        let fr = try loadFixtureSamples("test_fr")
        let pause = [Float](repeating: 0, count: 28_000) // 1.75 s silence to trigger end-of-turn commit
        let streamAudio = fr + pause + fr

        let engine = TinyASREngine()
        let locked = try await engine.startLiveSession(language: .fr, vocabulary: ["iPhone"])
        XCTAssertEqual(locked, "fr")

        var sawLiveText = false
        var sawContinuousCommit = false
        let chunkSize = 2560 // 160 ms
        var offset = 0
        while offset < streamAudio.count {
            let end = min(streamAudio.count, offset + chunkSize)
            let chunk = Array(streamAudio[offset..<end])
            if let update = try await engine.pushLiveAudio(chunk) {
                if !update.combinedText.isEmpty { sawLiveText = true }
                if update.didRefineCommit && !update.committedText.isEmpty { sawContinuousCommit = true }
            }
            offset = end
        }

        XCTAssertTrue(sawLiveText, "Expected real-time text during live streaming")
        XCTAssertTrue(sawContinuousCommit, "Expected continuous beam refinement commit during live streaming")

        let finalResult = try await engine.finishLiveSession(
            allCapturedSamples: streamAudio,
            language: .fr,
            vocabulary: ["iPhone"]
        )
        XCTAssertEqual(finalResult.resolvedLanguage, "fr")
        let occurrences = finalResult.text.lowercased().components(separatedBy: "bonjour").count - 1
        XCTAssertGreaterThanOrEqual(occurrences, 2, "Expected both streamed sentences in final result: \(finalResult.text)")
    }

    func testTinyASRLiveStreamingAutoDetectsEnglishMidStream() async throws {
        let en = try loadFixtureSamples("test_en")
        let pause = [Float](repeating: 0, count: 16_000)
        let streamAudio = en + pause + en

        let engine = TinyASREngine()
        let initial = try await engine.startLiveSession(language: .auto, autoFallbackCode: "fr")
        XCTAssertNil(initial)

        var detectedMidStream: String?
        let chunkSize = 2560
        var offset = 0
        while offset < streamAudio.count {
            let end = min(streamAudio.count, offset + chunkSize)
            if let update = try await engine.pushLiveAudio(Array(streamAudio[offset..<end])) {
                detectedMidStream = update.resolvedLanguage
            }
            offset = end
        }

        XCTAssertEqual(detectedMidStream, "en")
        let finalResult = try await engine.finishLiveSession(
            allCapturedSamples: streamAudio,
            language: .auto,
            autoFallbackCode: "fr"
        )
        XCTAssertEqual(finalResult.resolvedLanguage, "en")
        XCTAssertTrue(finalResult.text.lowercased().contains("dictation"), "Unexpected final text: \(finalResult.text)")
    }

    // MARK: - Real-time Translation Coordinator & History Backward Compatibility

    private actor MockTranslator: TextTranslator {
        private(set) var calls: [(text: String, src: String, dst: String)] = []
        let latencyMilliseconds: UInt64

        init(latencyMilliseconds: UInt64 = 0) {
            self.latencyMilliseconds = latencyMilliseconds
        }

        func availability(from sourceCode: String, to targetCode: String) async -> TranslationPackStatus {
            sourceCode.lowercased() == targetCode.lowercased() ? .sameLanguage : .installed
        }

        func translate(_ text: String, from sourceCode: String, to targetCode: String) async throws -> String {
            if latencyMilliseconds > 0 {
                try await Task.sleep(for: .milliseconds(latencyMilliseconds))
            }
            calls.append((text, sourceCode, targetCode))
            return "[\(sourceCode)->\(targetCode)] \(text)"
        }
    }

    @MainActor
    func testRealtimeTranslationCoordinatorDoesNotStarveUnder160msChunkStream() async throws {
        // Reproduces the real iPhone 160 ms audio chunk cadence (both growing text and repeated silence chunks).
        let mock = MockTranslator(latencyMilliseconds: 40)
        let coordinator = RealtimeTranslationCoordinator(translator: mock, cooldownMilliseconds: 60)

        var delivered: [String] = []
        var busyHistory: [Bool] = []

        // First partial + repeated identical 160 ms chunks during a pause: MUST translate immediately and NOT starve!
        let frames = [
            "Maman Alexandra",
            "Maman Alexandra est toujours",
            "Maman Alexandra est toujours la plus gentille.",
            "Maman Alexandra est toujours la plus gentille.",
            "Maman Alexandra est toujours la plus gentille.",
            "Maman Alexandra est toujours la plus gentille."
        ]

        for (idx, frame) in frames.enumerated() {
            coordinator.scheduleLiveTranslation(
                text: frame,
                from: "fr",
                to: "es",
                immediate: idx == 2,
                onBusyChange: { busyHistory.append($0) },
                onResult: { delivered.append($0) }
            )
            try await Task.sleep(for: .milliseconds(160))
        }

        // CRITICAL: translations MUST already have delivered DURING the 160 ms chunk stream (never starved until stop!)
        XCTAssertGreaterThanOrEqual(delivered.count, 2, "Expected live translations DURING 160 ms stream, got: \(delivered)")

        // Wait briefly for any trailing coalesced pass to settle
        try await Task.sleep(for: .milliseconds(150))

        XCTAssertEqual(delivered.last, "[fr->es] Maman Alexandra est toujours la plus gentille.")
        XCTAssertEqual(busyHistory.last, false, "Spinner must stop once latest live text is translated")

        // Repeated identical chunks must NOT trigger extra translation calls once completed
        let countBeforeDuplicate = await mock.calls.count
        coordinator.scheduleLiveTranslation(
            text: "Maman Alexandra est toujours la plus gentille.",
            from: "fr",
            to: "es",
            immediate: false
        ) { delivered.append($0) }
        try await Task.sleep(for: .milliseconds(100))
        let countAfterDuplicate = await mock.calls.count
        XCTAssertEqual(countAfterDuplicate, countBeforeDuplicate, "Identical chunk must not re-translate")

        // Same language clears cleanly
        let sameStatus = await coordinator.checkAvailability(from: "fr", to: "fr")
        XCTAssertEqual(sameStatus, .sameLanguage)

        let finalOut = try await coordinator.translateFinal(text: "Bonjour Moncton. Tout est prêt.", from: "fr", to: "es")
        XCTAssertEqual(finalOut, "[fr->es] Bonjour Moncton. Tout est prêt.")
    }

    func testHistoryStoreDecodesLegacyAndTranslatedRecords() throws {
        let legacyJSON = """
        [{"id":"11111111-1111-1111-1111-111111111111","createdAt":820263600,"text":"Ancienne dictée","languageCode":"fr","engineUsed":"TinyASR","audioDurationSeconds":2.0,"processingSeconds":0.1}]
        """
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("td-legacy-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try legacyJSON.data(using: .utf8)!.write(to: tmp)

        let store = HistoryStore(fileURL: tmp)
        XCTAssertEqual(store.records.count, 1)
        XCTAssertNil(store.records.first?.translatedText)

        let translated = DictationRecord(
            text: "Bonjour tout le monde.",
            languageCode: "fr",
            engineUsed: "TinyASR",
            audioDurationSeconds: 1.8,
            processingSeconds: 0.08,
            translatedText: "Hello everyone.",
            targetLanguageCode: "en"
        )
        store.append(translated)

        let reloaded = HistoryStore(fileURL: tmp)
        XCTAssertEqual(reloaded.records.count, 2)
        XCTAssertEqual(reloaded.records.first?.translatedText, "Hello everyone.")
        XCTAssertEqual(reloaded.records.first?.targetLanguageCode, "en")
    }

    // MARK: - Contextual Homophone Refinement & Phonetic Guard

    func testContextRefinementGuardFixesFrenchHomophonesIncludingPortToPorc() {
        let orig = "J'ai toujours préféré le port. Et puis si tu rajoutes le riz sauté à ça, c'est excellent."
        let cand = "J'ai toujours préféré le porc. Et puis si tu rajoutes le riz sauté à ça, c'est excellent."
        let outcome = ContextRefinementGuard.verifyAndApply(original: orig, candidate: cand, languageCode: "fr")
        XCTAssertEqual(outcome.text, cand)
        XCTAssertEqual(outcome.changes, [ContextualChange(original: "port", replacement: "porc")])

        let glass = ContextRefinementGuard.verifyAndApply(
            original: "Je bois un ver d'eau ou je lis le conte rendu.",
            candidate: "Je bois un verre d'eau où je lis le compte rendu.",
            languageCode: "fr"
        )
        XCTAssertEqual(glass.text, "Je bois un verre d'eau où je lis le compte rendu.")
        XCTAssertEqual(glass.changes.map(\.replacement), ["verre", "où", "compte"])
    }

    func testContextRefinementGuardFixesEnglishHomophones() {
        let res1 = ContextRefinementGuard.verifyAndApply(
            original: "There house is near the coast and I want to sea it.",
            candidate: "Their house is near the coast and I want to see it.",
            languageCode: "en"
        )
        XCTAssertEqual(res1.text, "Their house is near the coast and I want to see it.")
        XCTAssertEqual(res1.changes.map(\.replacement), ["Their", "see"])

        let res2 = ContextRefinementGuard.verifyAndApply(
            original: "Please right your name on the write line.",
            candidate: "Please write your name on the right line.",
            languageCode: "en"
        )
        XCTAssertEqual(res2.text, "Please write your name on the right line.")
    }

    func testContextRefinementGuardRejectsSynonymsRewritesNumbersNegationsAndChatter() {
        // Surgical patch: keeps verified phonetic fix (port -> porc) while REJECTING synonym rewrite (excellent -> délicieux)
        let orig = "J'ai toujours préféré le port. Et puis si tu rajoutes le riz sauté à ça, c'est excellent."
        let mixed = "J'ai toujours préféré le porc. Et puis si tu rajoutes le riz sauté à ça, c'est délicieux."
        let mixedOutcome = ContextRefinementGuard.verifyAndApply(original: orig, candidate: mixed, languageCode: "fr")
        XCTAssertEqual(
            mixedOutcome.text,
            "J'ai toujours préféré le porc. Et puis si tu rajoutes le riz sauté à ça, c'est excellent."
        )
        XCTAssertEqual(mixedOutcome.changes, [ContextualChange(original: "port", replacement: "porc")])

        // Reject unrelated food hallucination (port -> poulet)
        let hallucinated = "J'ai toujours préféré le poulet. Et puis si tu rajoutes le riz sauté à ça, c'est excellent."
        let hallOutcome = ContextRefinementGuard.verifyAndApply(original: orig, candidate: hallucinated, languageCode: "fr")
        XCTAssertFalse(hallOutcome.didChange)
        XCTAssertEqual(hallOutcome.text, orig)

        // Reject LLM meta-chatter
        let chatter = ContextRefinementGuard.verifyAndApply(
            original: orig,
            candidate: "Voici le texte corrigé : J'ai toujours préféré le porc.",
            languageCode: "fr"
        )
        XCTAssertFalse(chatter.didChange)

        // Reject altering numbers or negations
        let protected = ContextRefinementGuard.verifyAndApply(
            original: "Je ne veux pas deux parts.",
            candidate: "Je ne veux plus trois parts.",
            languageCode: "fr"
        )
        XCTAssertFalse(protected.didChange)
    }

    private struct MockContextProposer: TextContextProposer {
        let mode: ContextRefinerAvailability
        let proposed: String

        func availability(for languageCode: String) -> ContextRefinerAvailability { mode }
        func proposeCorrection(for text: String, languageCode: String, vocabulary: [String]) async throws -> String { proposed }
    }

    @MainActor
    func testContextualRefinerRespectsAvailabilityAndMinimumLength() async {
        let raw = "J'ai toujours préféré le port avec du riz sauté."
        let fixed = "J'ai toujours préféré le porc avec du riz sauté."

        let active = ContextualRefiner(proposer: MockContextProposer(mode: .available, proposed: fixed))
        let out = await active.refine(text: raw, languageCode: "fr", vocabulary: [])
        XCTAssertEqual(out.text, fixed)
        XCTAssertEqual(out.changes, [ContextualChange(original: "port", replacement: "porc")])

        // Short 2-word clip skipped cleanly
        let shortOut = await active.refine(text: "Le port.", languageCode: "fr", vocabulary: [])
        XCTAssertFalse(shortOut.didChange)

        // Unavailable model fails open cleanly with raw ASR text
        let off = ContextualRefiner(proposer: MockContextProposer(mode: .unavailable("off"), proposed: fixed))
        let offOut = await off.refine(text: raw, languageCode: "fr", vocabulary: [])
        XCTAssertFalse(offOut.didChange)
        XCTAssertEqual(offOut.text, raw)
    }

    func testContextRefinementGuardFixesMultiWordPhoneticMergeMonTempsToMoncton() {
        let orig = "Bon, moi, je pense que Dieppe, pour vivre avec les enfants, est nettement mieux que mon temps."
        let cand = "Bon, moi, je pense que Dieppe, pour vivre avec les enfants, est nettement mieux que Moncton."
        let outcome = ContextRefinementGuard.verifyAndApply(original: orig, candidate: cand, languageCode: "fr")
        XCTAssertEqual(outcome.text, cand)
        XCTAssertEqual(outcome.changes, [ContextualChange(original: "mon temps", replacement: "Moncton")])

        // Must reject phonetically unrelated city substitution (mon temps -> Toronto)
        let unrelated = "Bon, moi, je pense que Dieppe, pour vivre avec les enfants, est nettement mieux que Toronto."
        let rejected = ContextRefinementGuard.verifyAndApply(original: orig, candidate: unrelated, languageCode: "fr")
        XCTAssertFalse(rejected.didChange)
        XCTAssertEqual(rejected.text, orig)
    }

    // MARK: - Local Audio Storage (.m4a)

    func testAudioStorageSavesM4AAppendsAndCleansUpOnHistoryDelete() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("td-audio-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let samples = try loadFixtureSamples("test_fr")
        let recID = UUID()

        // 1. Save single recording as compact M4A
        let filename = try AudioStorage.saveM4A(samples: samples, recordID: recID, directory: tmpDir)
        let fileURL = AudioStorage.fileURL(for: filename, directory: tmpDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let size1 = AudioStorage.totalStorageBytes(in: tmpDir)
        XCTAssertGreaterThan(size1, 2_000)

        // 2. Read back saved M4A and verify samples round-trip
        let readBack = try AudioStorage.readSamples16kMono(from: fileURL)
        XCTAssertGreaterThan(readBack.count, samples.count / 2)

        // 3. Append a second clip (continuation session) and verify file grows cleanly
        let filename2 = try AudioStorage.saveM4A(
            samples: samples,
            recordID: recID,
            appendingToExistingFilename: filename,
            directory: tmpDir
        )
        XCTAssertEqual(filename2, filename)
        let size2 = AudioStorage.totalStorageBytes(in: tmpDir)
        XCTAssertGreaterThan(size2, size1)

        // 4. Verify HistoryStore deletion removes the associated .m4a file from disk
        let historyFile = tmpDir.appendingPathComponent("history.json")
        let store = HistoryStore(fileURL: historyFile, recordingsDirectory: tmpDir)
        store.append(DictationRecord(
            id: recID,
            text: "Test audio sauvegardé",
            languageCode: "fr",
            engineUsed: "TinyASR",
            audioDurationSeconds: 3.0,
            processingSeconds: 0.1,
            audioFilename: filename2
        ))
        store.delete(id: recID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertEqual(AudioStorage.totalStorageBytes(in: tmpDir), 0)
    }

    // MARK: - Mode Réunion : Disk Streaming, Hierarchical Minutes & Retention

    private actor MockMeetingBackend: MeetingSummarizerBackend {
        private(set) var receivedChunks: [String] = []
        private(set) var receivedMarkersContext: String = ""

        nonisolated func availability(for languageCode: String) -> ContextRefinerAvailability {
            .available
        }

        func extractChunk(
            text: String,
            markersContext: String,
            languageCode: String
        ) async throws -> ChunkExtractionResult {
            receivedChunks.append(text)
            receivedMarkersContext = markersContext
            let index = receivedChunks.count
            return ChunkExtractionResult(
                summary: "Synthèse du bloc \(index).",
                keyPoints: ["Point clé \(index)"],
                decisions: index == 1 ? ["Valider le calendrier Q3"] : [],
                actions: index == 2
                    ? [MeetingAction(task: "Envoyer le budget", owner: "Hadrien", dueDate: "vendredi")]
                    : []
            )
        }

        func synthesizeFinal(
            title: String?,
            chunkResults: [ChunkExtractionResult],
            markersContext: String,
            languageCode: String
        ) async throws -> MeetingReport {
            MeetingReport(
                executiveSummary: "Réunion \(title ?? "sans titre") couvrant \(chunkResults.count) blocs.",
                keyPoints: chunkResults.flatMap(\.keyPoints),
                decisions: chunkResults.flatMap(\.decisions),
                actions: chunkResults.flatMap(\.actions)
            )
        }
    }

    func testMeetingReportGeneratorSplitsLongTranscriptAndSynthesizesHierarchically() async throws {
        let paragraphs = (1...8).map { i in
            "Paragraphe \(i) de la rencontre hebdomadaire à Moncton concernant l'avancement du produit, le calendrier de livraison et les validations techniques requises avant la mise en production."
        }
        let longTranscript = paragraphs.joined(separator: "\n\n")
        XCTAssertGreaterThan(longTranscript.count, 1_300)

        let chunks = MeetingReportGenerator.splitIntoChunks(longTranscript, maxCharacters: 450)
        XCTAssertGreaterThanOrEqual(chunks.count, 3)
        for chunk in chunks {
            XCTAssertFalse(chunk.isEmpty)
            XCTAssertLessThanOrEqual(chunk.count, 450, "Chunk exceeded maxCharacters limit")
        }
        for i in 1...8 {
            XCTAssertTrue(chunks.contains { $0.contains("Paragraphe \(i)") }, "Missing paragraph \(i) after chunking")
        }

        let mock = MockMeetingBackend()
        let generator = MeetingReportGenerator(backend: mock, maxChunkCharacters: 450)
        let markers = [MeetingMarker(timestamp: 135, label: "Budget Q3")]

        actor ProgressLog {
            var steps: [(Int, Int)] = []
            func record(_ current: Int, _ total: Int) { steps.append((current, total)) }
        }
        let progressLog = ProgressLog()

        let report = try await generator.generate(
            title: "Comité produit",
            transcript: longTranscript,
            markers: markers,
            languageCode: "fr"
        ) { current, total in
            await progressLog.record(current, total)
        }

        let recordedChunks = await mock.receivedChunks
        XCTAssertEqual(recordedChunks.count, chunks.count)
        let markersCtx = await mock.receivedMarkersContext
        XCTAssertTrue(markersCtx.contains("02:15 : Budget Q3"))

        let steps = await progressLog.steps
        XCTAssertEqual(steps.count, chunks.count + 1)
        XCTAssertEqual(steps.first?.0, 1)
        XCTAssertEqual(steps.last?.0, chunks.count + 1)
        XCTAssertEqual(steps.last?.1, chunks.count + 1)

        XCTAssertEqual(report.decisions, ["Valider le calendrier Q3"])
        XCTAssertEqual(report.actions.count, 1)
        XCTAssertEqual(report.actions.first?.owner, "Hadrien")

        // Verify deterministic Markdown rendering
        let record = DictationRecord(
            kind: .meeting,
            title: "Comité produit",
            text: longTranscript,
            languageCode: "fr",
            engineUsed: "TinyASR",
            audioDurationSeconds: 1845,
            processingSeconds: 1.2,
            markers: markers,
            segments: [MeetingSegment(timestamp: 12, text: "Bonjour à tous.")],
            meetingReport: report,
            reportStatus: .ready
        )
        let md = MeetingMarkdownExporter.render(record: record)
        XCTAssertTrue(md.contains("# Comité produit"))
        XCTAssertTrue(md.contains("## \(L10n.tr("report.section.summary"))"))
        XCTAssertTrue(md.contains("## \(L10n.tr("report.section.key_points"))"))
        XCTAssertTrue(md.contains("## \(L10n.tr("report.section.decisions"))"))
        XCTAssertTrue(md.contains("- [ ] Envoyer le budget (*Hadrien*\(L10n.tr("md.due_inline", "vendredi")))"))
        XCTAssertTrue(md.contains("- `02:15` Budget Q3"))
        XCTAssertTrue(md.contains("**[00:12]** Bonjour à tous."))
    }

    func testDiskAudioStreamWriterStreamsAndEncodesM4AOffMainThread() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("td-meeting-stream-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let samples = try loadFixtureSamples("test_fr")
        let cafURL = tmpDir.appendingPathComponent("live-capture.caf")
        let writer = try DiskAudioStreamWriter(tempURL: cafURL)

        let chunkSize = 2560
        var offset = 0
        while offset < samples.count {
            let end = min(samples.count, offset + chunkSize)
            writer.append(Array(samples[offset..<end]))
            offset = end
        }
        let framesWritten = await writer.finish()
        XCTAssertEqual(framesWritten, Int64(samples.count))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cafURL.path))

        let recID = UUID()
        let m4aName = try AudioStorage.encodeCAFToM4A(cafURL: cafURL, recordID: recID, directory: tmpDir)
        let m4aURL = AudioStorage.fileURL(for: m4aName, directory: tmpDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: m4aURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cafURL.path), "Temporary CAF must be deleted after M4A encode")
        XCTAssertGreaterThan(AudioStorage.totalStorageBytes(in: tmpDir), 2_000)

        let decoded = try AudioStorage.readSamples16kMono(from: m4aURL)
        XCTAssertGreaterThan(decoded.count, samples.count / 2)
    }

    func testHistoryStorePreservesMeetingsPast200DictationCapAndTogglesActions() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("td-meeting-cap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let historyURL = tmpDir.appendingPathComponent("history.json")
        let store = HistoryStore(fileURL: historyURL, recordingsDirectory: tmpDir)

        let action1 = MeetingAction(task: "Finaliser le devis", owner: "Alex", dueDate: "lundi")
        let marker1 = MeetingMarker(timestamp: 65, label: "Repère 1")
        let meeting = DictationRecord(
            kind: .meeting,
            title: "Point client important",
            text: "Transcription de la réunion client.",
            languageCode: "fr",
            engineUsed: "TinyASR",
            audioDurationSeconds: 3720,
            processingSeconds: 0.4,
            markers: [marker1],
            meetingReport: MeetingReport(
                executiveSummary: "Résumé.",
                keyPoints: ["Budget validé"],
                decisions: ["Lancer phase 2"],
                actions: [action1]
            ),
            reportStatus: .ready
        )
        store.append(meeting)

        // Append 205 quick dictations: quick dictations cap at 200, meeting MUST remain untouched.
        for i in 1...205 {
            store.append(DictationRecord(
                text: "Dictée rapide \(i)",
                languageCode: "fr",
                engineUsed: "TinyASR",
                audioDurationSeconds: 2.0,
                processingSeconds: 0.05
            ))
        }

        XCTAssertEqual(store.records.count, 201, "Expected 200 dictations + 1 preserved meeting")
        XCTAssertNotNil(store.record(for: meeting.id), "Meetings must never be evicted by the 200-dictation cap")

        // Toggle action completion, rename meeting & marker, verify persistence across reload
        store.toggleMeetingAction(recordID: meeting.id, actionID: action1.id)
        store.rename(id: meeting.id, title: "Point client Q3")
        store.renameMarker(recordID: meeting.id, markerID: marker1.id, label: "Validation budget")

        let reloaded = HistoryStore(fileURL: historyURL, recordingsDirectory: tmpDir)
        let persistedMeeting = try XCTUnwrap(reloaded.record(for: meeting.id))
        XCTAssertEqual(persistedMeeting.displayTitle, "Point client Q3")
        XCTAssertEqual(persistedMeeting.meetingReport?.actions.first?.isCompleted, true)
        XCTAssertEqual(persistedMeeting.markers?.first?.label, "Validation budget")

        // Verify duration formatting across s / min / h in active locale
        XCTAssertEqual(DurationFormatter.compact(45), L10n.tr("duration.seconds", 45))
        XCTAssertEqual(DurationFormatter.compact(125), L10n.tr("duration.minutes", 2))
        XCTAssertEqual(DurationFormatter.compact(3720), L10n.tr("duration.hours_minutes", 1, 2))
        XCTAssertEqual(DurationFormatter.clock(135), "02:15")
        XCTAssertEqual(DurationFormatter.clock(3725), "01:02:05")
    }

    // MARK: - Six-Language UI Localization Integrity

    func testAllSixInterfaceLanguagesResolveCoreKeysAndInfoPlist() throws {
        let supportedLanguages = ["en", "fr", "es", "de", "it", "pt"]
        let criticalKeys = [
            "app.name",
            "tab.dictate",
            "tab.history",
            "tab.settings",
            "dictate.ready.title",
            "dictate.dock.meeting",
            "history.filter.meetings",
            "report.section.summary",
            "report.section.actions",
            "meeting.setup.start_button",
            "settings.interface_language",
            "error.mic_denied"
        ]

        var dictateTabLabels = Set<String>()
        for lang in supportedLanguages {
            let lprojPath = try XCTUnwrap(
                Bundle.main.path(forResource: lang, ofType: "lproj"),
                "Missing compiled .lproj bundle for language '\(lang)'"
            )
            let langBundle = try XCTUnwrap(Bundle(path: lprojPath))

            for key in criticalKeys {
                let value = L10n.tr(key, in: langBundle)
                XCTAssertNotEqual(value, key, "Key '\(key)' fell back untranslated in '\(lang)'")
                XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            dictateTabLabels.insert(L10n.tr("tab.dictate", in: langBundle))

            // Verify InfoPlist.strings compiled for microphone permission prompt
            let micUsage = langBundle.localizedString(forKey: "NSMicrophoneUsageDescription", value: nil, table: "InfoPlist")
            XCTAssertNotEqual(micUsage, "NSMicrophoneUsageDescription", "Missing InfoPlist localization in '\(lang)'")
            XCTAssertTrue(micUsage.contains("Vokel"), "Expected brand name 'Vokel' in InfoPlist[\(lang)]: \(micUsage)")
        }

        // Verify translations are genuinely localized across languages (not duplicated English)
        XCTAssertGreaterThanOrEqual(dictateTabLabels.count, 5, "Expected distinct localized Dictate tab labels across languages, got: \(dictateTabLabels)")
    }

    private actor PartiallyFilteredMeetingBackend: MeetingSummarizerBackend {
        let failAll: Bool
        private var callIndex = 0

        init(failAll: Bool) { self.failAll = failAll }

        nonisolated func availability(for languageCode: String) -> ContextRefinerAvailability { .available }

        func extractChunk(text: String, markersContext: String, languageCode: String) async throws -> ChunkExtractionResult {
            callIndex += 1
            if failAll || callIndex == 2 {
                throw MeetingReportError.safetyFiltered
            }
            return ChunkExtractionResult(
                summary: "Bloc conservé \(callIndex).",
                keyPoints: ["Point \(callIndex)"],
                decisions: [],
                actions: []
            )
        }

        func synthesizeFinal(
            title: String?,
            chunkResults: [ChunkExtractionResult],
            markersContext: String,
            languageCode: String
        ) async throws -> MeetingReport {
            MeetingReport(
                executiveSummary: chunkResults.map(\.summary).joined(separator: " "),
                keyPoints: chunkResults.flatMap(\.keyPoints),
                decisions: [],
                actions: []
            )
        }
    }

    func testMeetingReportGeneratorIsolatesGuardrailViolationWithoutCrashingWholeMeeting() async throws {
        let transcript = (1...12).map { i in
            "Paragraphe \(i) de la réunion sur l'architecture technique et les jalons de livraison."
        }.joined(separator: "\n\n")

        let partial = MeetingReportGenerator(backend: PartiallyFilteredMeetingBackend(failAll: false), maxChunkCharacters: 400)
        let report = try await partial.generate(title: "Test", transcript: transcript, markers: [], languageCode: "fr") { _, _ in }
        XCTAssertFalse(report.executiveSummary.isEmpty, "Meeting minutes must still succeed when only one chunk is filtered")
        XCTAssertGreaterThanOrEqual(report.keyPoints.count, 2)

        let allFiltered = MeetingReportGenerator(backend: PartiallyFilteredMeetingBackend(failAll: true), maxChunkCharacters: 400)
        do {
            _ = try await allFiltered.generate(title: "Test", transcript: transcript, markers: [], languageCode: "fr") { _, _ in }
            XCTFail("Expected safetyFiltered error when every chunk is refused")
        } catch let err as MeetingReportError {
            XCTAssertEqual(err, .safetyFiltered)
            XCTAssertEqual(err.localizedDescription, L10n.tr("error.meeting.safety_filtered"))
        }
    }

    func testActionButtonShortcutsAndControlIntentConfiguration() throws {
        XCTAssertEqual(VokelShortcuts.appShortcuts.count, 3)
        XCTAssertFalse(OpenVokelDictationIntent.isDiscoverable)
        XCTAssertTrue(ToggleDictationIntent.supportedModes.contains(.foreground))
        XCTAssertTrue(CopyLastDictationIntent.supportedModes.contains(.background))
        XCTAssertTrue(OpenVokelDictationIntent.supportedModes.contains(.foreground))
        XCTAssertTrue(ToggleKeyboardStandbyIntent.isDiscoverable)
        XCTAssertEqual(ToggleKeyboardStandbyIntent.supportedModes, .background)
        XCTAssertFalse(SetKeyboardStandbyIntent.isDiscoverable)
        XCTAssertEqual(SetKeyboardStandbyIntent.supportedModes, .background)
        XCTAssertFalse(StopKeyboardStandbyIntent.isDiscoverable)
        XCTAssertEqual(StopKeyboardStandbyIntent.supportedModes, .background)

        // Configurable keyboard standby duration defaults to 15 min and persists cleanly
        let suite = UserDefaults(suiteName: "ca.gth.vokel.tests.standby.\(UUID().uuidString)")!
        XCTAssertEqual(KeyboardStandbyDuration.load(from: suite), .fifteenMinutes)
        KeyboardStandbyDuration.thirtyMinutes.save(to: suite)
        XCTAssertEqual(KeyboardStandbyDuration.load(from: suite), .thirtyMinutes)

        // Live Activity language badge normalization
        let autoState = VokelKeyboardActivityAttributes.ContentState(isRecording: false, armedUntil: Date().addingTimeInterval(600), languageCode: "auto", translationTargetCode: "off")
        XCTAssertEqual(autoState.languageBadge, "AUTO")
        let frToEn = VokelKeyboardActivityAttributes.ContentState(isRecording: true, armedUntil: Date().addingTimeInterval(600), languageCode: "fr", translationTargetCode: "en")
        XCTAssertEqual(frToEn.languageBadge, "FR -> EN")
        let frToFr = VokelKeyboardActivityAttributes.ContentState(isRecording: false, armedUntil: Date().addingTimeInterval(600), languageCode: "fr", translationTargetCode: "fr")
        XCTAssertEqual(frToFr.languageBadge, "FR")
    }

    func testTinyASRLiveMultilingualMeetingSwitchesFrenchToEnglishMidStream() async throws {
        let frSamples = try loadFixtureSamples("test_fr")
        let enSamples = try loadFixtureSamples("test_en")
        let pauseSilence = [Float](repeating: 0, count: 16_000) // 1.0 s pause between speakers
        let combined = frSamples + pauseSilence + enSamples

        let engine = TinyASREngine()
        let initial = try await engine.startLiveSession(
            language: .auto,
            autoFallbackCode: "fr",
            candidateCodes: ["fr", "en"],
            continuousLanguageSwitching: true
        )
        XCTAssertNil(initial, "Auto multilingual session must wait for initial speech before locking language")

        var detectedLanguages: [String] = []
        var switchedCount = 0
        var segmentsByLang: [(lang: String, text: String)] = []

        let chunkSize = 2560 // 160 ms chunks matching AVAudioEngine tap
        var offset = 0
        while offset < combined.count {
            let end = min(offset + chunkSize, combined.count)
            let chunk = Array(combined[offset..<end])
            if let update = try await engine.pushLiveAudio(chunk) {
                if detectedLanguages.last != update.resolvedLanguage {
                    detectedLanguages.append(update.resolvedLanguage)
                }
                if update.didSwitchLanguage {
                    switchedCount += 1
                }
                if let delta = update.newCommittedDelta, !delta.isEmpty {
                    segmentsByLang.append((update.resolvedLanguage, delta))
                }
            }
            offset = end
        }

        let finalResult = try await engine.finishLiveSession(
            allCapturedSamples: [],
            language: .auto,
            autoFallbackCode: "fr"
        )

        XCTAssertTrue(detectedLanguages.contains("fr"), "Expected French detected first, got: \(detectedLanguages)")
        XCTAssertTrue(detectedLanguages.contains("en"), "Expected automatic switch to English mid-meeting, got: \(detectedLanguages)")
        XCTAssertGreaterThanOrEqual(switchedCount, 1, "Expected at least one live language switch event")
        XCTAssertEqual(finalResult.resolvedLanguage, "en", "Final active language should reflect the English closing speaker")

        let lower = finalResult.text.lowercased()
        // Ban ambiguous cross-language tokens like "local" so both languages are genuinely proven.
        XCTAssertTrue(
            lower.contains("bonjour") || lower.contains("dictée") || lower.contains("français"),
            "Expected unambiguous French portion preserved in final multilingual transcript, got: \(finalResult.text)"
        )
        XCTAssertTrue(
            lower.contains("hello") || lower.contains("voice") || lower.contains("dictation") || lower.contains("english"),
            "Expected unambiguous English portion transcribed accurately after mid-meeting switch, got: \(finalResult.text)"
        )
        XCTAssertFalse(finalResult.segments.isEmpty, "Expected canonical timed segments on finishLiveSession")
        XCTAssertTrue(finalResult.segments.contains { $0.languageCode == "fr" })
        XCTAssertTrue(finalResult.segments.contains { $0.languageCode == "en" && $0.timestamp > 1.0 })
    }

    // MARK: - Lot A & Lot B Hardening Regression Tests

    func testContextRefinementGuardRejectsAllHighRiskTrapPairsAndSingleQuoteDoesNotCrash() {
        // Single-character quote candidates must never crash stripAccidentalQuotes.
        XCTAssertFalse(ContextRefinementGuard.verifyAndApply(original: "Bonjour tout le monde.", candidate: "\"", languageCode: "fr").didChange)
        XCTAssertFalse(ContextRefinementGuard.verifyAndApply(original: "Bonjour tout le monde.", candidate: "«", languageCode: "fr").didChange)

        let englishTraps: [(String, String)] = [
            ("We can deploy today without risk.", "We can't deploy today without risk."),
            ("We can't deploy today without risk.", "We can deploy today without risk."),
            ("You should approve this budget now.", "You shouldn't approve this budget now."),
            ("They could finish the work tomorrow.", "They couldn't finish the work tomorrow."),
            ("We need fifteen units for the lab.", "We need fifty units for the lab."),
            ("The budget covers thirteen new licenses.", "The budget covers thirty new licenses."),
            ("We ordered sixteen servers this morning.", "We ordered sixty servers this morning.")
        ]
        for (orig, cand) in englishTraps {
            let outcome = ContextRefinementGuard.verifyAndApply(original: orig, candidate: cand, languageCode: "en")
            XCTAssertFalse(outcome.didChange, "Trap pair must be rejected: '\(orig)' -> '\(cand)'")
            XCTAssertEqual(outcome.text, orig)
        }

        let frenchTraps: [(String, String)] = [
            ("Le dossier est posé dessus la table.", "Le dossier est posé dessous la table."),
            ("Ce poisson vient directement de Shediac.", "Ce poison vient directement de Shediac."),
            ("Je viendrai demain matin à neuf heures.", "Je viendrais demain matin à neuf heures."),
            ("Nous aurons plus de budget en mars.", "Nous aurons moins de budget en mars.")
        ]
        for (orig, cand) in frenchTraps {
            let outcome = ContextRefinementGuard.verifyAndApply(original: orig, candidate: cand, languageCode: "fr")
            XCTAssertFalse(outcome.didChange, "French trap pair must be rejected: '\(orig)' -> '\(cand)'")
            XCTAssertEqual(outcome.text, orig)
        }
    }

    private struct TailFixingProposer: TextContextProposer {
        func availability(for languageCode: String) -> ContextRefinerAvailability { .available }
        func proposeCorrection(for text: String, languageCode: String, vocabulary: [String]) async throws -> String {
            text.replacingOccurrences(of: "le port", with: "le porc")
        }
    }

    @MainActor
    func testContextualRefinerRefinesTrailingWindowBeyond2000Characters() async {
        let prefixParagraph = String(repeating: "Nous validons le calendrier de production avec toute l'équipe de Moncton. ", count: 35)
        let tailSentence = "Et pour le repas de midi, j'ai toujours préféré le port avec du riz sauté."
        let longText = prefixParagraph + tailSentence
        XCTAssertGreaterThan(longText.count, 2400)

        let refiner = ContextualRefiner(proposer: TailFixingProposer())
        let outcome = await refiner.refine(text: longText, languageCode: "fr", vocabulary: [])
        XCTAssertTrue(outcome.didChange, "Long dictations > 2000 chars must refine trailing window instead of bailing out")
        XCTAssertTrue(outcome.text.hasPrefix(prefixParagraph), "Earlier prefix outside trailing window must remain untouched")
        XCTAssertTrue(outcome.text.hasSuffix("j'ai toujours préféré le porc avec du riz sauté."))
    }

    func testHistoryStoreQuarantinesCorruptJSONReconcilesOrphansAndPreservesCompletedActions() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vokel-history-hardening-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let historyURL = tmpDir.appendingPathComponent("history.json")
        let corruptPayload = "{ broken json payload from abrupt kill"
        try corruptPayload.data(using: .utf8)!.write(to: historyURL)

        let store = HistoryStore(fileURL: historyURL, recordingsDirectory: tmpDir)
        XCTAssertTrue(store.records.isEmpty)
        let backupURL = try XCTUnwrap(store.lastQuarantinedBackupURL, "Corrupt history.json must be quarantined before writing")
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path))
        XCTAssertEqual(try String(contentsOf: backupURL, encoding: .utf8), corruptPayload)

        // Append two meetings stuck in .generating (one without report, one with existing report + checked action)
        let orphanNoReport = DictationRecord(
            kind: .meeting,
            title: "Orphan No Report",
            text: "Texte réunion",
            languageCode: "fr",
            engineUsed: "TinyASR",
            audioDurationSeconds: 120,
            processingSeconds: 0.2,
            reportStatus: .generating
        )
        let completedAction = MeetingAction(task: "Envoyer facture", owner: "Hadrien", dueDate: "vendredi", isCompleted: true)
        let orphanWithReport = DictationRecord(
            kind: .meeting,
            title: "Orphan With Report",
            text: "Texte réunion 2",
            languageCode: "fr",
            engineUsed: "TinyASR",
            audioDurationSeconds: 180,
            processingSeconds: 0.2,
            meetingReport: MeetingReport(
                executiveSummary: "Ancien résumé.",
                keyPoints: ["Point 1"],
                decisions: [],
                actions: [completedAction]
            ),
            reportStatus: .generating
        )
        store.append(orphanNoReport)
        store.append(orphanWithReport)
        store.reconcileOrphanedGeneratingReports()

        XCTAssertEqual(store.record(for: orphanNoReport.id)?.reportStatus, .failed)
        XCTAssertEqual(store.record(for: orphanNoReport.id)?.reportError, L10n.tr("error.meeting.interrupted_generation"))
        XCTAssertEqual(store.record(for: orphanWithReport.id)?.reportStatus, .ready)

        // Regenerate report: checked action checkbox MUST be preserved across regeneration!
        let regenerated = MeetingReport(
            executiveSummary: "Nouveau résumé.",
            keyPoints: ["Point 1"],
            decisions: [],
            actions: [
                MeetingAction(task: "Envoyer facture", owner: "Hadrien", dueDate: "lundi", isCompleted: false),
                MeetingAction(task: "Envoyer facture", owner: "Alex", dueDate: "mardi", isCompleted: false)
            ]
        )
        store.updateMeetingReport(id: orphanWithReport.id, report: regenerated, status: .ready)
        let updatedActions = try XCTUnwrap(store.record(for: orphanWithReport.id)?.meetingReport?.actions)
        XCTAssertEqual(updatedActions.count, 2)
        XCTAssertEqual(updatedActions[0].isCompleted, true, "Previously completed action for Hadrien must stay checked")
        XCTAssertEqual(updatedActions[1].isCompleted, false, "Different owner on same task must not inherit completion")
    }

    func testMeetingSessionJournalRotatingCAFCrashRecoveryAndBoundedFileDecode() async throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vokel-journal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)

        let sessionID = UUID()
        let manifest = MeetingSessionManifest(
            sessionID: sessionID,
            createdAt: Date(),
            title: "Réunion critique",
            languageCode: "fr",
            candidateLanguageCodes: ["fr", "en"],
            generateReport: true,
            saveAudio: true
        )
        let journal = try MeetingSessionJournal(manifest: manifest, rootDirectory: tmpRoot)
        journal.rewriteSegments([
            MeetingSegment(timestamp: 1.5, text: "Bonjour tout le monde.", languageCode: "fr"),
            MeetingSegment(timestamp: 11.2, text: "Deuxième bloc après rotation.", languageCode: "fr")
        ])
        journal.appendMarker(MeetingMarker(timestamp: 5.0, label: "Point budget"))
        await journal.flush()

        // Stream > 12 s of real French speech with 10-second rotation -> produces audio-0001.caf and audio-0002.caf
        let fr = try loadFixtureSamples("test_fr")
        let pause = [Float](repeating: 0, count: 16_000)
        let longClip = fr + pause + fr + pause + fr + pause + fr // > 12 s
        let writer = try DiskAudioStreamWriter(sessionDirectory: journal.directory, segmentDurationSeconds: 10)
        var offset = 0
        while offset < longClip.count {
            let end = min(longClip.count, offset + 4000)
            writer.append(Array(longClip[offset..<end]))
            offset = end
        }
        let frames = await writer.finish()
        XCTAssertEqual(frames, Int64(longClip.count))

        let discovered = MeetingSessionJournal.discoverOrphanedSessions(rootDirectory: tmpRoot)
        XCTAssertEqual(discovered.count, 1)
        let recovered = try XCTUnwrap(discovered.first)
        XCTAssertEqual(recovered.manifest.sessionID, sessionID)
        XCTAssertEqual(recovered.segments.count, 2)
        XCTAssertEqual(recovered.markers.count, 1)
        XCTAssertGreaterThanOrEqual(recovered.audioSegmentURLs.count, 2, "Expected rotating Int16 CAF segments")

        // Encode segments with deleteSourceOnSuccess = false -> M4A created AND original CAF segments preserved
        let outDir = tmpRoot.appendingPathComponent("Recordings", isDirectory: true)
        let m4aName = try AudioStorage.encodeCAFSegmentsToM4A(
            cafURLs: recovered.audioSegmentURLs,
            recordID: sessionID,
            directory: outDir,
            deleteSourceOnSuccess: false
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: AudioStorage.fileURL(for: m4aName, directory: outDir).path))
        XCTAssertTrue(recovered.audioSegmentURLs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

        // Verify bounded-RAM CAF file fallback transcription on real speech
        let engine = TinyASREngine()
        let decoded = try await engine.transcribeCAFSegments(
            cafURLs: recovered.audioSegmentURLs,
            language: .fr,
            autoFallbackCode: "fr"
        )
        XCTAssertTrue(decoded.text.lowercased().contains("bonjour"), "Expected decoded French speech from CAF segments, got: \(decoded.text)")
        XCTAssertFalse(decoded.segments.isEmpty)
    }

    func testTinyASRLiveAutoModeIgnoresLeadingSilenceBeforeLockingLanguage() async throws {
        let silence = [Float](repeating: 0, count: 48_000) // 3.0 s pure leading silence
        let en = try loadFixtureSamples("test_en")
        let streamAudio = silence + en

        let engine = TinyASREngine()
        let initial = try await engine.startLiveSession(language: .auto, autoFallbackCode: "fr", candidateCodes: ["fr", "en"])
        XCTAssertNil(initial)

        var lockedDuringSilence = false
        var detectedAfterSpeech: String?
        let chunkSize = 2560
        var offset = 0
        while offset < streamAudio.count {
            let end = min(streamAudio.count, offset + chunkSize)
            if let update = try await engine.pushLiveAudio(Array(streamAudio[offset..<end])) {
                if offset < silence.count {
                    lockedDuringSilence = true
                }
                detectedAfterSpeech = update.resolvedLanguage
            }
            offset = end
        }

        XCTAssertFalse(lockedDuringSilence, "Auto-LID must NOT lock fallback language during pure leading silence")
        XCTAssertEqual(detectedAfterSpeech, "en", "Auto-LID must detect English once actual speech arrives")

        let finalResult = try await engine.finishLiveSession(
            allCapturedSamples: [],
            language: .auto,
            autoFallbackCode: "fr"
        )
        XCTAssertEqual(finalResult.resolvedLanguage, "en")
        XCTAssertTrue(finalResult.text.lowercased().contains("dictation") || finalResult.text.lowercased().contains("hello"),
                      "Unexpected text after leading silence: \(finalResult.text)")
    }

    private actor StressMeetingBackend: MeetingSummarizerBackend {
        private(set) var maxSynthesizeBatchSize = 0
        private(set) var synthesizeCallCount = 0
        private(set) var markersSeenPerExtract: [String] = []
        private var extractAttempts = 0
        private var rateLimitInjected = false

        nonisolated func availability(for languageCode: String) -> ContextRefinerAvailability { .available }

        func extractChunk(text: String, markersContext: String, languageCode: String) async throws -> ChunkExtractionResult {
            extractAttempts += 1
            if extractAttempts == 3 && !rateLimitInjected {
                rateLimitInjected = true
                throw MeetingReportError.rateLimited
            }
            if text.contains("SEGMENT_BLOCKED_BY_FILTER") {
                throw MeetingReportError.safetyFiltered
            }
            markersSeenPerExtract.append(markersContext)
            let owner = (markersSeenPerExtract.count % 2 == 0) ? "Alice" : "Bob"
            return ChunkExtractionResult(
                summary: "Résumé bloc \(markersSeenPerExtract.count) couvrant l'avancement.",
                keyPoints: ["Point \(markersSeenPerExtract.count)"],
                decisions: markersSeenPerExtract.count == 1 ? ["Lancer le déploiement"] : [],
                actions: [MeetingAction(task: "Relire la PR", owner: owner, dueDate: nil)]
            )
        }

        func synthesizeFinal(
            title: String?,
            chunkResults: [ChunkExtractionResult],
            markersContext: String,
            languageCode: String
        ) async throws -> MeetingReport {
            synthesizeCallCount += 1
            maxSynthesizeBatchSize = max(maxSynthesizeBatchSize, chunkResults.count)
            // Preserve distinct (task, owner) pairs across reduction
            var seen = Set<String>()
            var uniqueActions: [MeetingAction] = []
            for act in chunkResults.flatMap(\.actions) {
                let key = "\(act.task.lowercased())|\((act.owner ?? "").lowercased())"
                if seen.insert(key).inserted { uniqueActions.append(act) }
            }
            return MeetingReport(
                executiveSummary: "Synthèse (\(chunkResults.count) blocs).",
                keyPoints: Array(chunkResults.flatMap(\.keyPoints).prefix(6)),
                decisions: chunkResults.flatMap(\.decisions),
                actions: uniqueActions
            )
        }
    }

    func testMeetingReportGeneratorMultiLevelReductionWindowedMarkersRetryAndPartialCoverage() async throws {
        // 40 timed segments (~1 per minute, ~360 chars each <= 450 maxChunkCharacters -> 40 distinct chunks)
        let segments: [MeetingSegment] = (0..<40).map { idx in
            let body = idx == 4
                ? "SEGMENT_BLOCKED_BY_FILTER " + String(repeating: "Contenu sensible. ", count: 18)
                : "Segment \(idx + 1) : " + String(repeating: "Discussion technique sur le calendrier de livraison Vokel. ", count: 6)
            return MeetingSegment(timestamp: Double(idx * 60), text: body, languageCode: "fr")
        }
        let markers = [
            MeetingMarker(timestamp: 120, label: "Marker Début"),
            MeetingMarker(timestamp: 1200, label: "Marker Milieu"),
            MeetingMarker(timestamp: 2280, label: "Marker Fin")
        ]

        let backend = StressMeetingBackend()
        let generator = MeetingReportGenerator(
            backend: backend,
            maxChunkCharacters: 450,
            maxReductionFanIn: 6,
            maxReductionDigestCharacters: 3200,
            retryBaseDelayMilliseconds: 5
        )

        let result = try await generator.generateWithCoverage(
            title: "Comité 40 minutes",
            transcript: segments.map(\.text).joined(separator: "\n\n"),
            segments: segments,
            markers: markers,
            languageCode: "fr"
        ) { _, _ in }

        let maxBatch = await backend.maxSynthesizeBatchSize
        let synthCalls = await backend.synthesizeCallCount
        let seenMarkers = await backend.markersSeenPerExtract

        XCTAssertLessThanOrEqual(maxBatch, 6, "Multi-level reduction must keep every synthesizeFinal batch <= 6 blocks (got \(maxBatch))")
        XCTAssertGreaterThan(synthCalls, 1, "40 blocks must trigger multi-level recursive reduction rounds")
        XCTAssertTrue(result.coverage.isPartial, "Expected partial coverage when 1 of 40 blocks is safety-filtered")
        XCTAssertEqual(result.coverage.processedBlocks, 39)
        XCTAssertEqual(result.coverage.skippedBlocks, 1)
        XCTAssertEqual(result.coverage.totalBlocks, 40)

        // Windowed markers: opening chunk MUST NOT receive the 38:00 closing marker, and closing chunk MUST receive it.
        XCTAssertFalse(seenMarkers.first?.contains("Marker Fin") ?? true, "Opening block must not be flooded with closing marker")
        XCTAssertTrue(seenMarkers.contains { $0.contains("Marker Fin") }, "Closing block must receive closing marker")

        // Action dedup preserves same task assigned to different owners (Alice and Bob)
        let owners = Set(result.report.actions.compactMap(\.owner))
        XCTAssertEqual(owners, ["Alice", "Bob"])
    }

    @MainActor
    func testRealtimeTranslationCoordinatorCancellationDoesNotClobberNewWorker() async throws {
        let mock = MockTranslator(latencyMilliseconds: 120)
        let coordinator = RealtimeTranslationCoordinator(translator: mock, cooldownMilliseconds: 20)

        var staleDelivered: [String] = []
        var freshDelivered: [String] = []
        var freshBusy: [Bool] = []

        coordinator.scheduleLiveTranslation(
            text: "Ancienne dictée",
            from: "fr",
            to: "en",
            immediate: true,
            onResult: { staleDelivered.append($0) }
        )
        try await Task.sleep(for: .milliseconds(25))

        // Cancel worker 1 and immediately start worker 2 while worker 1 unwinds
        coordinator.reset()
        coordinator.scheduleLiveTranslation(
            text: "Nouvelle dictée active",
            from: "fr",
            to: "en",
            immediate: true,
            onBusyChange: { freshBusy.append($0) },
            onResult: { freshDelivered.append($0) }
        )

        try await Task.sleep(for: .milliseconds(250))

        XCTAssertTrue(staleDelivered.isEmpty, "Cancelled worker must not deliver stale translation")
        XCTAssertEqual(freshDelivered.last, "[fr->en] Nouvelle dictée active")
        XCTAssertEqual(freshBusy.last, false, "Worker 2 must finish cleanly without its state clobbered by cancelled worker 1")
    }

    // MARK: - Offline Voice Readout (AVSpeechSynthesizer)

    @MainActor
    private final class MockSpeechDriver: SpeechSynthesizerDriver {
        var onUtteranceFinished: (@MainActor (ObjectIdentifier) -> Void)?
        var onUtteranceCancelled: (@MainActor (ObjectIdentifier) -> Void)?
        private(set) var spokenUtterances: [(id: ObjectIdentifier, text: String, rate: Float)] = []
        private(set) var stopCount = 0

        func speak(_ utterance: AVSpeechUtterance) {
            spokenUtterances.append((ObjectIdentifier(utterance), utterance.speechString, utterance.rate))
        }

        func stopImmediate() {
            stopCount += 1
        }

        func emitFinished(index: Int) {
            onUtteranceFinished?(spokenUtterances[index].id)
        }

        func emitCancelled(index: Int) {
            onUtteranceCancelled?(spokenUtterances[index].id)
        }
    }

    func testSpeechVoiceSelectorPrefersUserRegionalLocaleAndChunkerSplitsCleanly() {
        XCTAssertEqual(
            SpeechVoiceSelector.preferredLocaleIdentifier(for: "fr", userPreferredLanguages: ["fr-CA", "en-CA"]),
            "fr-CA"
        )
        XCTAssertEqual(
            SpeechVoiceSelector.preferredLocaleIdentifier(for: "en", userPreferredLanguages: ["fr-CA", "en-CA"]),
            "en-CA"
        )
        XCTAssertEqual(
            SpeechVoiceSelector.preferredLocaleIdentifier(for: "es", userPreferredLanguages: ["fr-CA"]),
            "es-ES"
        )
        XCTAssertEqual(
            SpeechVoiceSelector.preferredLocaleIdentifier(for: "pt", userPreferredLanguages: ["en-US"]),
            "pt-BR"
        )

        XCTAssertTrue(SpeechReadoutChunker.split("   \n  ").isEmpty)
        let longText = (1...12).map { "Phrase numéro \($0) traduite localement sur l'appareil sans aucun serveur distant." }
            .joined(separator: " ")
        let chunks = SpeechReadoutChunker.split(longText, maxCharacters: 220)
        XCTAssertGreaterThanOrEqual(chunks.count, 4)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.count, 220)
        }
        XCTAssertEqual(chunks.joined(separator: " "), longText)
    }

    @MainActor
    func testSpeechReadoutControllerHandlesToggleMutualExclusionAndStaleCancelRace() {
        let driver = MockSpeechDriver()
        let readout = SpeechReadoutController(driver: driver, manageAudioSession: false)

        var willStartCalls = 0
        readout.onWillStartSpeaking = { willStartCalls += 1 }

        // 1. Start speaking multi-chunk text A
        let textA = String(repeating: "Bonjour tout le monde depuis Moncton. ", count: 20)
        readout.toggleSpeak(text: textA, languageCode: "fr", sourceID: "dictate.translation", rate: SpeechRatePreset.slow.rateValue)
        XCTAssertTrue(readout.isSpeaking)
        XCTAssertTrue(readout.isSpeaking(sourceID: "dictate.translation"))
        XCTAssertEqual(willStartCalls, 1)
        XCTAssertGreaterThanOrEqual(driver.spokenUtterances.count, 2)
        XCTAssertEqual(driver.spokenUtterances[0].rate, SpeechRatePreset.slow.rateValue, accuracy: 0.001)

        // 2. Rapidly switch to source B before source A finishes; delayed didCancel from A MUST NOT clobber B!
        let aUtteranceIndex = 0
        readout.toggleSpeak(text: "Hello from Vokel.", languageCode: "en", sourceID: "detail.translation.1", rate: SpeechRatePreset.fast.rateValue)
        let bUtteranceIndex = driver.spokenUtterances.count - 1
        XCTAssertTrue(readout.isSpeaking(sourceID: "detail.translation.1"))
        XCTAssertFalse(readout.isSpeaking(sourceID: "dictate.translation"))

        driver.emitCancelled(index: aUtteranceIndex)
        XCTAssertTrue(readout.isSpeaking, "Delayed didCancel from previous speech generation must not stop active session B")
        XCTAssertTrue(readout.isSpeaking(sourceID: "detail.translation.1"))

        // 3. Completing B's utterance resets speaking state cleanly
        driver.emitFinished(index: bUtteranceIndex)
        XCTAssertFalse(readout.isSpeaking)
        XCTAssertNil(readout.activeSourceID)

        // 4. Tapping toggleSpeak on an already-speaking source stops it immediately
        readout.toggleSpeak(text: "Hola mundo.", languageCode: "es", sourceID: "dictate.translation")
        XCTAssertTrue(readout.isSpeaking(sourceID: "dictate.translation"))
        readout.toggleSpeak(text: "Hola mundo.", languageCode: "es", sourceID: "dictate.translation")
        XCTAssertFalse(readout.isSpeaking)
        XCTAssertNil(readout.activeSourceID)
    }

    // MARK: - VokelKeyboard Bridge, Cursor Formatter & Loopback Auth

    func testKeyboardTextFormatterHandlesCursorSpacingCapitalizationInlineAndTTL() {
        XCTAssertEqual(KeyboardTextFormatter.formatForInsertion(beforeCursor: nil, text: "bonjour tout le monde"), "Bonjour tout le monde")
        XCTAssertEqual(KeyboardTextFormatter.formatForInsertion(beforeCursor: "", text: "hello world"), "Hello world")
        XCTAssertEqual(KeyboardTextFormatter.formatForInsertion(beforeCursor: "Première ligne.\n", text: "deuxième ligne"), "Deuxième ligne")
        XCTAssertEqual(KeyboardTextFormatter.formatForInsertion(beforeCursor: "Première ligne.\n   ", text: "suite"), "Suite")
        XCTAssertEqual(KeyboardTextFormatter.formatForInsertion(beforeCursor: "Bonjour.", text: "comment ça va ?"), " Comment ça va ?")
        XCTAssertEqual(KeyboardTextFormatter.formatForInsertion(beforeCursor: "Bonjour ", text: "Parce que c'est prêt"), "parce que c'est prêt")
        XCTAssertEqual(KeyboardTextFormatter.formatForInsertion(beforeCursor: "Je prépare la démo", text: "Parce que tout marche"), " parce que tout marche")
        XCTAssertEqual(KeyboardTextFormatter.formatForInsertion(beforeCursor: "J'", text: "arrive dans deux minutes"), "arrive dans deux minutes")
        XCTAssertEqual(KeyboardTextFormatter.formatForInsertion(beforeCursor: "l’", text: "application est prête"), "application est prête")
        XCTAssertEqual(KeyboardTextFormatter.formatForInsertion(beforeCursor: "Texte", text: "   "), "")

        // Inline flattening prevents multi-sentence paragraphs (\n\n) from breaking chat bubbles or clipping preview
        XCTAssertEqual(KeyboardTextFormatter.inline("Première phrase.\n\nDeuxième phrase.\n  Troisième."), "Première phrase. Deuxième phrase. Troisième.")
        XCTAssertEqual(KeyboardTextFormatter.formatForInsertion(beforeCursor: "Salut.", text: "Première.\n\nDeuxième."), " Première. Deuxième.")

        // Same-language translation normalization prevents FR -> FR
        XCTAssertEqual(KeyboardTextFormatter.normalizedTranslationTarget(sourceCode: "fr", targetCode: "fr"), "off")
        XCTAssertEqual(KeyboardTextFormatter.normalizedTranslationTarget(sourceCode: "FR", targetCode: "fr"), "off")
        XCTAssertEqual(KeyboardTextFormatter.normalizedTranslationTarget(sourceCode: "auto", targetCode: "fr"), "fr")
        XCTAssertEqual(KeyboardTextFormatter.normalizedTranslationTarget(sourceCode: "fr", targetCode: "en"), "en")
        XCTAssertEqual(KeyboardTextFormatter.normalizedTranslationTarget(sourceCode: "es", targetCode: "off"), "off")

        // 15-minute retention TTL for Shared Keychain lastText
        let now = Date().timeIntervalSince1970
        let fresh = KeyboardSharedSession(port: 0, token: "", armedUntilEpoch: 0, lastText: "Bonjour", lastTextUpdatedAt: now - 60, themeMode: "dark")
        let expired = KeyboardSharedSession(port: 0, token: "", armedUntilEpoch: 0, lastText: "Secret ancien", lastTextUpdatedAt: now - 16 * 60, themeMode: "dark")
        XCTAssertEqual(fresh.freshLastText, "Bonjour")
        XCTAssertEqual(expired.freshLastText, "")

        // One-time deep-link arming nonce prevents untrusted external links from arming mic and blocks replay
        let nonce = VokelSharedKeychain.issueArmNonce()
        XCTAssertEqual(nonce.count, 64)
        XCTAssertFalse(VokelSharedKeychain.consumeValidArmNonce(nil))
        XCTAssertFalse(VokelSharedKeychain.consumeValidArmNonce("wrong-nonce"))
        // Wrong attempt burned the ticket -> issuing a fresh one succeeds exactly once
        let freshNonce = VokelSharedKeychain.issueArmNonce()
        XCTAssertTrue(VokelSharedKeychain.consumeValidArmNonce(freshNonce))
        XCTAssertFalse(VokelSharedKeychain.consumeValidArmNonce(freshNonce), "Arming nonce must be strictly single-use")

        XCTAssertTrue(KeyboardBridgeAuth.matches(expected: "abc123", provided: "abc123"))
        XCTAssertFalse(KeyboardBridgeAuth.matches(expected: "abc123", provided: "abc124"))
        XCTAssertFalse(KeyboardBridgeAuth.matches(expected: "abc123", provided: "abc12"))
        XCTAssertFalse(KeyboardBridgeAuth.matches(expected: "abc123", provided: nil))
        XCTAssertFalse(KeyboardBridgeAuth.matches(expected: "", provided: ""))
    }

    private func sendRawLoopbackHTTP(port: UInt16, rawRequest: String) async throws -> String {
        let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
        let conn = NWConnection(to: endpoint, using: .tcp)
        let queue = DispatchQueue(label: "ca.gth.vokel.tests.rawhttp")

        return try await withCheckedThrowingContinuation { continuation in
            final class Box: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                func finish(_ block: () -> Void) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !done else { return }
                    done = true
                    block()
                }
            }
            let box = Box()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: Data(rawRequest.utf8), completion: .contentProcessed { sendErr in
                        if let sendErr {
                            box.finish {
                                conn.cancel()
                                continuation.resume(throwing: sendErr)
                            }
                            return
                        }
                        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, recvErr in
                            box.finish {
                                conn.cancel()
                                if let recvErr {
                                    continuation.resume(throwing: recvErr)
                                } else {
                                    continuation.resume(returning: String(data: data ?? Data(), encoding: .utf8) ?? "")
                                }
                            }
                        }
                    })
                case .failed(let err):
                    box.finish {
                        conn.cancel()
                        continuation.resume(throwing: err)
                    }
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }
    }

    @MainActor
    func testKeyboardSessionServerLoopbackEnforcesAuthRejectsMalformedFramingAndNormalizesConfig() async throws {
        let server = KeyboardSessionServer()
        let armed = await server.armSession(startAudioStandby: false)
        XCTAssertTrue(armed)
        defer {
            if server.isArmed {
                Task { await server.disarmSession() }
            }
        }

        let port = server.currentPort
        let token = server.currentAuthToken
        XCTAssertGreaterThan(port, 0)
        XCTAssertEqual(token.count, 64)

        // Idempotent re-arm keeps the same loopback listener intact
        let rearmed = await server.armSession(startAudioStandby: false)
        XCTAssertTrue(rearmed)
        XCTAssertEqual(server.currentPort, port)

        // P0 framing security: negative & oversized Content-Length must return 400 Bad Request without crashing server
        let negResp = try await sendRawLoopbackHTTP(
            port: port,
            rawRequest: "POST /config HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Vokel-Token: \(token)\r\nContent-Length: -5\r\n\r\n"
        )
        XCTAssertTrue(negResp.hasPrefix("HTTP/1.1 400"), "Expected 400 Bad Request for negative Content-Length, got: \(negResp)")

        let hugeResp = try await sendRawLoopbackHTTP(
            port: port,
            rawRequest: "POST /config HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Vokel-Token: \(token)\r\nContent-Length: 9999999\r\n\r\n"
        )
        XCTAssertTrue(hugeResp.hasPrefix("HTTP/1.1 400"), "Expected 400 Bad Request for oversized Content-Length, got: \(hugeResp)")

        let stateURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/state"))
        let configURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/config"))

        // 1. Missing token -> 401 Unauthorized
        let (_, unauthResp) = try await URLSession.shared.data(from: stateURL)
        XCTAssertEqual((unauthResp as? HTTPURLResponse)?.statusCode, 401)

        // 2. Wrong token -> 401 Unauthorized
        var badReq = URLRequest(url: stateURL)
        badReq.setValue("wrong-token", forHTTPHeaderField: "X-Vokel-Token")
        let (_, badResp) = try await URLSession.shared.data(for: badReq)
        XCTAssertEqual((badResp as? HTTPURLResponse)?.statusCode, 401)

        // 3. Valid token GET /state -> 200 OK & armed with monotonic stateRevision
        var okReq = URLRequest(url: stateURL)
        okReq.setValue(token, forHTTPHeaderField: "X-Vokel-Token")
        let (okData, okResp) = try await URLSession.shared.data(for: okReq)
        XCTAssertEqual((okResp as? HTTPURLResponse)?.statusCode, 200)
        let state = try JSONDecoder().decode(KeyboardBridgeState.self, from: okData)
        XCTAssertEqual(state.status, .armed)
        XCTAssertGreaterThan(state.stateRevision, 0)
        XCTAssertGreaterThan(state.remainingStandbySeconds, 0)

        // 4. Valid token POST /config -> updates keyboard session WITHOUT mutating DictationController host state
        let hostLangBefore = DictationController.shared.selectedLanguage
        let hostTargetBefore = DictationController.shared.translationTarget

        var cfgReq = URLRequest(url: configURL)
        cfgReq.httpMethod = "POST"
        cfgReq.setValue(token, forHTTPHeaderField: "X-Vokel-Token")
        cfgReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        cfgReq.httpBody = try JSONEncoder().encode(KeyboardConfigRequest(languageCode: "es", translationTargetCode: "en"))
        let (cfgData, cfgResp) = try await URLSession.shared.data(for: cfgReq)
        XCTAssertEqual((cfgResp as? HTTPURLResponse)?.statusCode, 200)
        let updated = try JSONDecoder().decode(KeyboardBridgeState.self, from: cfgData)
        XCTAssertEqual(updated.languageCode, "es")
        XCTAssertEqual(updated.translationTargetCode, "en")
        XCTAssertGreaterThan(updated.stateRevision, state.stateRevision)
        XCTAssertEqual(DictationController.shared.selectedLanguage, hostLangBefore)
        XCTAssertEqual(DictationController.shared.translationTarget, hostTargetBefore)

        // 5. Same-language config (FR -> FR) automatically normalizes translation target to "off"
        cfgReq.httpBody = try JSONEncoder().encode(KeyboardConfigRequest(languageCode: "fr", translationTargetCode: "fr"))
        let (sameData, sameResp) = try await URLSession.shared.data(for: cfgReq)
        XCTAssertEqual((sameResp as? HTTPURLResponse)?.statusCode, 200)
        let sameState = try JSONDecoder().decode(KeyboardBridgeState.self, from: sameData)
        XCTAssertEqual(sameState.languageCode, "fr")
        XCTAssertEqual(sameState.translationTargetCode, "off")
        XCTAssertGreaterThan(sameState.stateRevision, updated.stateRevision)

        // 6. Disarm cleanly shuts down listener
        await server.disarmSession()
        XCTAssertFalse(server.isArmed)
        XCTAssertEqual(server.currentPort, 0)
        XCTAssertNil(server.activeSessionID)

        // 7. Background AudioRecordingIntent strict contract: arming with requireLiveActivity fails cleanly when unavailable
        let bgFailed = await server.armSession(startAudioStandby: false, allowStoppingHostRecording: false, requireLiveActivity: true)
        XCTAssertFalse(bgFailed)
        XCTAssertFalse(server.isArmed)
        XCTAssertEqual(server.lastErrorMessage, L10n.tr("keyboard.error.live_activity_required"))
    }

    @MainActor
    func testStopKeyboardStandbyIntentRespectsSessionIDOwnership() async throws {
        let shared = KeyboardSessionServer.shared
        let armed = await shared.armSession(startAudioStandby: false)
        XCTAssertTrue(armed)
        defer {
            if shared.isActiveOrArming {
                Task { await shared.disarmSession() }
            }
        }
        let realSessionID = try XCTUnwrap(shared.activeSessionID)

        // Delayed Stop tap from an older Live Activity MUST NOT disarm the new session!
        let staleStop = StopKeyboardStandbyIntent(sessionID: "stale-old-session-id")
        _ = try await staleStop.perform()
        XCTAssertTrue(shared.isArmed, "Stale Live Activity Stop button must not disarm a newer session")

        // Matching sessionID Stop tap disarms cleanly.
        let matchingStop = StopKeyboardStandbyIntent(sessionID: realSessionID)
        _ = try await matchingStop.perform()
        XCTAssertFalse(shared.isArmed, "Matching Live Activity Stop button must disarm the active session")
    }

    // MARK: - Cross-Device .vokel Package & External Audio/Transcript Import

    func testVokelPackageRoundTripPreservesAudioSegmentsMarkersAndAssignsFreshID() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vokel-transfer-roundtrip-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let srcRecDir = tmpRoot.appendingPathComponent("SourceRecordings", isDirectory: true)
        let dstRecDir = tmpRoot.appendingPathComponent("DestRecordings", isDirectory: true)
        try FileManager.default.createDirectory(at: srcRecDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dstRecDir, withIntermediateDirectories: true)

        let frSamples = try loadFixtureSamples("test_fr")
        let sourceID = UUID()
        let savedAudio = try AudioStorage.saveM4A(samples: frSamples, recordID: sourceID, directory: srcRecDir)
        let expectedDuration = try XCTUnwrap(AudioStorage.probeAudioDuration(at: AudioStorage.fileURL(for: savedAudio, directory: srcRecDir)))

        let originalDate = Date(timeIntervalSince1970: 1_798_600_000)
        let original = DictationRecord(
            id: sourceID,
            createdAt: originalDate,
            kind: .meeting,
            title: "Comité Recherche iPad -> iPhone",
            text: "Bonjour tout le monde.\n\nWe need to finalize the release.",
            languageCode: "fr",
            engineUsed: SpeechEngineChoice.tinyASR.rawValue,
            audioDurationSeconds: expectedDuration,
            processingSeconds: 1.4,
            translatedText: "Hello everyone.\n\nWe need to finalize the release.",
            targetLanguageCode: "en",
            audioFilename: savedAudio,
            markers: [
                MeetingMarker(timestamp: 1.2, label: "Budget Q2"),
                MeetingMarker(timestamp: 3.0, label: "Action équipe")
            ],
            segments: [
                MeetingSegment(timestamp: 0.4, text: "Bonjour tout le monde.", languageCode: "fr"),
                MeetingSegment(timestamp: 2.1, text: "We need to finalize the release.", languageCode: "en")
            ],
            meetingReport: nil,
            reportStatus: .generating, // Stale in-flight status must be sanitized to .none on export/import
            reportError: "transient old error"
        )

        let packageURL = tmpRoot.appendingPathComponent("meeting.vokel")
        let exportedURL = try VokelTransferService.exportPackage(
            for: original,
            recordingsDirectory: srcRecDir,
            destinationURL: packageURL
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportedURL.path))

        let imported = try VokelTransferService.extractPackage(from: exportedURL, recordingsDirectory: dstRecDir)
        XCTAssertNotEqual(imported.id, original.id, "Imported record must receive a fresh UUID to avoid collisions")
        XCTAssertEqual(imported.kind, .meeting)
        XCTAssertEqual(imported.title, original.title)
        XCTAssertEqual(imported.text, original.text)
        XCTAssertEqual(imported.languageCode, "fr")
        XCTAssertEqual(imported.translatedText, original.translatedText)
        XCTAssertEqual(imported.targetLanguageCode, "en")
        XCTAssertEqual(Int(imported.createdAt.timeIntervalSince1970), Int(originalDate.timeIntervalSince1970))
        XCTAssertEqual(imported.segments?.count, 2)
        XCTAssertEqual(imported.segments?[0].languageCode, "fr")
        XCTAssertEqual(imported.segments?[1].languageCode, "en")
        XCTAssertEqual(imported.markers?.count, 2)
        XCTAssertEqual(imported.markers?[0].label, "Budget Q2")
        XCTAssertEqual(imported.reportStatus, MeetingReportStatus.none, "Imported meeting without report must never arrive stuck in .generating")
        XCTAssertNil(imported.reportError)

        let importedAudioFilename = try XCTUnwrap(imported.audioFilename)
        XCTAssertEqual(importedAudioFilename, "\(imported.id.uuidString).m4a")
        let importedAudioURL = AudioStorage.fileURL(for: importedAudioFilename, directory: dstRecDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: importedAudioURL.path))
        let importedDuration = try XCTUnwrap(AudioStorage.probeAudioDuration(at: importedAudioURL))
        XCTAssertEqual(importedDuration, expectedDuration, accuracy: 0.15)
    }

    func testVokelPackageTextOnlyRoundTripSucceedsWithoutAudio() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vokel-transfer-textonly-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let dstRecDir = tmpRoot.appendingPathComponent("DestRecordings", isDirectory: true)
        try FileManager.default.createDirectory(at: dstRecDir, withIntermediateDirectories: true)

        let original = DictationRecord(
            kind: .meeting,
            title: "Notes sans audio",
            text: "Premier point sur l'architecture locale.",
            languageCode: "fr",
            engineUsed: "TinyASR",
            audioDurationSeconds: 95,
            processingSeconds: 0.8
        )

        let packageURL = tmpRoot.appendingPathComponent("text-only.vokel")
        _ = try VokelTransferService.exportPackage(for: original, recordingsDirectory: tmpRoot, destinationURL: packageURL)
        let imported = try VokelTransferService.extractPackage(from: packageURL, recordingsDirectory: dstRecDir)
        XCTAssertNil(imported.audioFilename)
        XCTAssertEqual(imported.title, "Notes sans audio")
        XCTAssertEqual(imported.text, original.text)
        XCTAssertEqual(imported.audioDurationSeconds, 95, accuracy: 0.01)
    }

    func testVokelPackageRejectsCorruptionAndLeavesZeroOrphanAudioFiles() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vokel-transfer-corrupt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let srcRecDir = tmpRoot.appendingPathComponent("Src", isDirectory: true)
        let dstRecDir = tmpRoot.appendingPathComponent("Dst", isDirectory: true)
        try FileManager.default.createDirectory(at: srcRecDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dstRecDir, withIntermediateDirectories: true)

        let frSamples = try loadFixtureSamples("test_fr")
        let recID = UUID()
        let saved = try AudioStorage.saveM4A(samples: frSamples, recordID: recID, directory: srcRecDir)
        let record = DictationRecord(
            id: recID,
            kind: .meeting,
            title: "Integrity test",
            text: "Bonjour",
            languageCode: "fr",
            engineUsed: "TinyASR",
            audioDurationSeconds: 2.0,
            processingSeconds: 0.3,
            audioFilename: saved
        )
        let validURL = tmpRoot.appendingPathComponent("valid.vokel")
        _ = try VokelTransferService.exportPackage(for: record, recordingsDirectory: srcRecDir, destinationURL: validURL)
        let validBytes = try Data(contentsOf: validURL)

        // 1. Bad magic header
        var badMagic = validBytes
        badMagic[0] = 0x00
        let badMagicURL = tmpRoot.appendingPathComponent("bad-magic.vokel")
        try badMagic.write(to: badMagicURL)
        XCTAssertThrowsError(try VokelTransferService.extractPackage(from: badMagicURL, recordingsDirectory: dstRecDir)) { err in
            XCTAssertEqual(err as? VokelTransferError, .invalidMagic)
        }

        // 2. Truncated payload
        let truncatedURL = tmpRoot.appendingPathComponent("truncated.vokel")
        try validBytes.prefix(validBytes.count - 16).write(to: truncatedURL)
        XCTAssertThrowsError(try VokelTransferService.extractPackage(from: truncatedURL, recordingsDirectory: dstRecDir)) { err in
            XCTAssertEqual(err as? VokelTransferError, .corruptStructure)
        }

        // 3. Trailing garbage bytes
        var trailing = validBytes
        trailing.append(contentsOf: [0xDE, 0xAD, 0xBE, 0xEF])
        let trailingURL = tmpRoot.appendingPathComponent("trailing.vokel")
        try trailing.write(to: trailingURL)
        XCTAssertThrowsError(try VokelTransferService.extractPackage(from: trailingURL, recordingsDirectory: dstRecDir)) { err in
            XCTAssertEqual(err as? VokelTransferError, .corruptStructure)
        }

        // 4. Bit-flip in audio payload -> SHA-256 mismatch
        var flipped = validBytes
        flipped[flipped.count - 1] ^= 0xFF
        let flippedURL = tmpRoot.appendingPathComponent("flipped.vokel")
        try flipped.write(to: flippedURL)
        XCTAssertThrowsError(try VokelTransferService.extractPackage(from: flippedURL, recordingsDirectory: dstRecDir)) { err in
            XCTAssertEqual(err as? VokelTransferError, .checksumMismatch)
        }

        // 5. Oversized manifest length (> 10 MiB)
        var hugeHeader = Data(VokelTransferService.magicBytes)
        var hugeLen = UInt32(50 * 1024 * 1024).bigEndian
        withUnsafeBytes(of: &hugeLen) { hugeHeader.append(contentsOf: $0) }
        let hugeURL = tmpRoot.appendingPathComponent("huge-manifest.vokel")
        try hugeHeader.write(to: hugeURL)
        XCTAssertThrowsError(try VokelTransferService.extractPackage(from: hugeURL, recordingsDirectory: dstRecDir)) { err in
            XCTAssertEqual(err as? VokelTransferError, .manifestTooLarge)
        }

        // 6. Future unsupported schema version
        let futureManifest = VokelTransferManifest(
            schemaVersion: 99,
            exportedAt: Date(),
            record: VokelTransferredRecord(from: record),
            audioFileExtension: nil,
            audioByteCount: 0,
            audioSHA256: nil
        )
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let mData = try enc.encode(futureManifest)
        var futurePkg = Data(VokelTransferService.magicBytes)
        var mLen = UInt32(mData.count).bigEndian
        withUnsafeBytes(of: &mLen) { futurePkg.append(contentsOf: $0) }
        futurePkg.append(mData)
        let futureURL = tmpRoot.appendingPathComponent("future-v99.vokel")
        try futurePkg.write(to: futureURL)
        XCTAssertThrowsError(try VokelTransferService.extractPackage(from: futureURL, recordingsDirectory: dstRecDir)) { err in
            XCTAssertEqual(err as? VokelTransferError, .unsupportedVersion(99))
        }

        // Zero orphaned files left in dstRecDir across all failure paths
        let leftover = try FileManager.default.contentsOfDirectory(at: dstRecDir, includingPropertiesForKeys: nil)
        XCTAssertTrue(leftover.isEmpty, "Failed package imports must leave zero orphan files, found: \(leftover)")
    }

    func testExternalStereo44kWAVImportsToM4AAndTranscribesWithTinyASR() async throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vokel-external-wav-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)

        // Upsample real 16 kHz French speech fixture into a 44.1 kHz STEREO WAV (simulating external recorder/macOS)
        let fr16k = try loadFixtureSamples("test_fr")
        let srcFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let stereo44k = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 2, interleaved: false)!
        let wavURL = tmpRoot.appendingPathComponent("external_stereo_44k.wav")

        let converter = try XCTUnwrap(AVAudioConverter(from: srcFormat, to: stereo44k))
        let inBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: AVAudioFrameCount(fr16k.count)))
        inBuf.frameLength = AVAudioFrameCount(fr16k.count)
        fr16k.withUnsafeBufferPointer { ptr in
            inBuf.floatChannelData![0].update(from: ptr.baseAddress!, count: fr16k.count)
        }
        let outCap = AVAudioFrameCount(Double(fr16k.count) * (44_100.0 / 16_000.0)) + 1024
        let outBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: stereo44k, frameCapacity: outCap))
        var fed = false
        var err: NSError?
        _ = converter.convert(to: outBuf, error: &err) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true
            status.pointee = .haveData
            return inBuf
        }
        XCTAssertNil(err)
        XCTAssertGreaterThan(outBuf.frameLength, 44_100)

        do {
            let wavWriter = try AVAudioFile(forWriting: wavURL, settings: stereo44k.settings)
            try wavWriter.write(from: outBuf)
        }

        // 1. Import external 44.1 kHz stereo WAV -> compact 16 kHz mono M4A
        let recDir = tmpRoot.appendingPathComponent("Recordings", isDirectory: true)
        let importedID = UUID()
        let imported = try AudioStorage.importAudioFile(from: wavURL, recordID: importedID, directory: recDir)
        XCTAssertEqual(imported.filename, "\(importedID.uuidString).m4a")
        XCTAssertEqual(imported.durationSeconds, Double(fr16k.count) / 16_000.0, accuracy: 0.2)

        // 2. Transcribe imported M4A AND original 44.1 kHz stereo WAV via streaming TinyASREngine.transcribeAudioFile
        let engine = TinyASREngine()
        let resFromWAV = try await engine.transcribeAudioFile(at: wavURL, language: .fr, autoFallbackCode: "fr")
        XCTAssertTrue(
            resFromWAV.text.lowercased().contains("bonjour"),
            "Expected streaming 44.1 kHz stereo WAV decode to recognize French speech, got: \(resFromWAV.text)"
        )
        let m4aURL = AudioStorage.fileURL(for: imported.filename, directory: recDir)
        let resFromM4A = try await engine.transcribeAudioFile(at: m4aURL, language: .fr, autoFallbackCode: "fr")
        XCTAssertTrue(
            resFromM4A.text.lowercased().contains("bonjour"),
            "Expected imported M4A decode to recognize French speech, got: \(resFromM4A.text)"
        )
    }

    func testTranscriptParserExtractsVokelMarkdownSegmentsAndPreservesPlainText() throws {
        let md = """
        # Comité Produit Hebdo

        - **Date**: 30 décembre 2026
        - **Durée**: 12 min
        - **Langue**: Français

        ## Repères

        - `00:10` Budget validé

        ## Transcription

        **[00:05 · FR]** Bonjour à tous, on commence le point produit.

        **[01:12 · EN]** Let's review the iPad import pipeline.
        """
        let parsedMD = try VokelTransferService.parseTranscriptText(md)
        XCTAssertEqual(parsedMD.titleSuggestion, "Comité Produit Hebdo")
        XCTAssertEqual(parsedMD.markers?.count, 1)
        XCTAssertEqual(parsedMD.markers?[0].label, "Budget validé")
        XCTAssertEqual(parsedMD.segments?.count, 2)
        XCTAssertEqual(parsedMD.segments?[0].timestamp, 5)
        XCTAssertEqual(parsedMD.segments?[0].languageCode, "fr")
        XCTAssertEqual(parsedMD.segments?[1].timestamp, 72)
        XCTAssertEqual(parsedMD.segments?[1].languageCode, "en")
        XCTAssertTrue(parsedMD.text.contains("Bonjour à tous"))
        XCTAssertTrue(parsedMD.text.contains("iPad import pipeline"))

        // German Vokel Markdown export heading ("Transkription") must be parsed identically
        let germanMD = """
        # Produktbesprechung

        - **Datum**: 30. Dezember 2026
        - **Dauer**: 5 Min.

        ## Transkription

        **[00:03 · DE]** Guten Tag zusammen.
        """
        let parsedDE = try VokelTransferService.parseTranscriptText(germanMD)
        XCTAssertEqual(parsedDE.titleSuggestion, "Produktbesprechung")
        XCTAssertEqual(parsedDE.segments?.count, 1)
        XCTAssertEqual(parsedDE.segments?[0].timestamp, 3)
        XCTAssertEqual(parsedDE.segments?[0].languageCode, "de")

        // Preamble before first timestamp MUST be preserved (never silently dropped)
        let withPreamble = """
        Participants: Hadrien, Alex
        Ordre du jour: Déploiement iOS

        [00:15] On commence la revue technique.
        [01:02] Tout est validé pour la mise en ligne.
        """
        let parsedPreamble = try VokelTransferService.parseTranscriptText(withPreamble)
        XCTAssertEqual(parsedPreamble.segments?.count, 3)
        XCTAssertEqual(parsedPreamble.segments?[0].timestamp, 0)
        XCTAssertTrue(parsedPreamble.text.contains("Participants: Hadrien, Alex"))
        XCTAssertTrue(parsedPreamble.text.contains("revue technique"))

        // UTF-8 BOM stripped + even-length Windows-1252/Latin-1 bytes never garbled as UTF-16
        let utf8WithBOM = Data([0xEF, 0xBB, 0xBF]) + "# Réunion BOM\nTexte simple.".data(using: .utf8)!
        let decodedBOM = try VokelTransferService.decodeTextData(utf8WithBOM)
        XCTAssertTrue(decodedBOM.hasPrefix("# Réunion BOM"))
        let cp1252Bytes = "Café résumé!".data(using: .windowsCP1252)! // 12 bytes (even length!)
        XCTAssertEqual(cp1252Bytes.count % 2, 0)
        let decodedCP1252 = try VokelTransferService.decodeTextData(cp1252Bytes)
        XCTAssertEqual(decodedCP1252, "Café résumé!")

        let plain = "Simple note de réunion sans horodatage.\nDeuxième paragraphe intact."
        let parsedPlain = try VokelTransferService.parseTranscriptText(plain)
        XCTAssertNil(parsedPlain.segments)
        XCTAssertEqual(parsedPlain.text, plain)
    }

    func testVokelPackageRejectsUnboundedDurationsAndDurationFormatterNeverTraps() throws {
        // DurationFormatter must never crash on non-finite, negative, or 1e300 values
        XCTAssertEqual(DurationFormatter.clock(.nan), "00:00")
        XCTAssertEqual(DurationFormatter.clock(.infinity), "00:00")
        XCTAssertEqual(DurationFormatter.clock(-42), "00:00")
        XCTAssertEqual(DurationFormatter.clock(1e300), "168:00:00")
        XCTAssertFalse(DurationFormatter.compact(1e300).isEmpty)

        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vokel-extreme-ts-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)

        let extremeRecord = DictationRecord(
            kind: .meeting,
            title: "Extreme",
            text: "Hello",
            languageCode: "en",
            engineUsed: "TinyASR",
            audioDurationSeconds: 1e300,
            processingSeconds: 1.0,
            segments: [MeetingSegment(timestamp: 1e300, text: "Boom")]
        )
        let pkgURL = tmpRoot.appendingPathComponent("extreme.vokel")
        _ = try VokelTransferService.exportPackage(for: extremeRecord, recordingsDirectory: tmpRoot, destinationURL: pkgURL)
        XCTAssertThrowsError(try VokelTransferService.extractPackage(from: pkgURL, recordingsDirectory: tmpRoot)) { err in
            XCTAssertEqual(err as? VokelTransferError, .corruptStructure)
        }
    }

    func testExternalStereoRightChannelOnlySpeechSurvivesDownmixAndTranscribes() async throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vokel-right-only-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)

        // Create a 44.1 kHz STEREO WAV with LEFT = 100% SILENCE and RIGHT = real French speech
        let fr16k = try loadFixtureSamples("test_fr")
        let srcMono16 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let mono44 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false)!
        let stereo44 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 2, interleaved: false)!

        let conv = try XCTUnwrap(AVAudioConverter(from: srcMono16, to: mono44))
        let inBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: srcMono16, frameCapacity: AVAudioFrameCount(fr16k.count)))
        inBuf.frameLength = AVAudioFrameCount(fr16k.count)
        fr16k.withUnsafeBufferPointer { ptr in
            inBuf.floatChannelData![0].update(from: ptr.baseAddress!, count: fr16k.count)
        }
        let outCap = AVAudioFrameCount(Double(fr16k.count) * (44_100.0 / 16_000.0)) + 1024
        let mono44Buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: mono44, frameCapacity: outCap))
        var fed = false
        var err: NSError?
        _ = conv.convert(to: mono44Buf, error: &err) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true
            status.pointee = .haveData
            return inBuf
        }
        XCTAssertNil(err)

        let stereoBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: stereo44, frameCapacity: mono44Buf.frameLength))
        stereoBuf.frameLength = mono44Buf.frameLength
        let n = Int(mono44Buf.frameLength)
        stereoBuf.floatChannelData![0].initialize(repeating: 0, count: n) // LEFT = silent!
        stereoBuf.floatChannelData![1].update(from: mono44Buf.floatChannelData![0], count: n) // RIGHT = speech!

        let wavURL = tmpRoot.appendingPathComponent("right_channel_only.wav")
        do {
            let writer = try AVAudioFile(forWriting: wavURL, settings: stereo44.settings)
            try writer.write(from: stereoBuf)
        }

        let recDir = tmpRoot.appendingPathComponent("Recordings", isDirectory: true)
        let imported = try AudioStorage.importAudioFile(from: wavURL, recordID: UUID(), directory: recDir)
        let m4aURL = AudioStorage.fileURL(for: imported.filename, directory: recDir)

        let engine = TinyASREngine()
        let result = try await engine.transcribeAudioFile(at: m4aURL, language: .fr, autoFallbackCode: "fr")
        XCTAssertTrue(
            result.text.lowercased().contains("bonjour"),
            "Right-channel-only stereo speech must survive mono downmix and transcribe accurately, got: \(result.text)"
        )
    }

    func testSaveM4AAppendingStreamsPriorAudioAndFailsClosedOnCorruptPriorFile() throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vokel-append-stream-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)

        let fr = try loadFixtureSamples("test_fr")
        let recID = UUID()
        let first = try AudioStorage.saveM4A(samples: fr, recordID: recID, directory: tmpRoot)
        let d1 = try XCTUnwrap(AudioStorage.probeAudioDuration(at: AudioStorage.fileURL(for: first, directory: tmpRoot)))

        let second = try AudioStorage.saveM4A(samples: fr, recordID: recID, appendingToExistingFilename: first, directory: tmpRoot)
        let d2 = try XCTUnwrap(AudioStorage.probeAudioDuration(at: AudioStorage.fileURL(for: second, directory: tmpRoot)))
        XCTAssertGreaterThan(d2, d1 * 1.8, "Appended M4A must preserve prior audio duration + new clip")

        // Corrupt existing file must throw instead of silently replacing user audio with only new samples
        let corruptName = "corrupt.m4a"
        let corruptURL = tmpRoot.appendingPathComponent(corruptName)
        let sentinel = Data("not-an-m4a-file".utf8)
        try sentinel.write(to: corruptURL)
        XCTAssertThrowsError(try AudioStorage.saveM4A(samples: fr, recordID: UUID(), appendingToExistingFilename: corruptName, directory: tmpRoot))
        XCTAssertEqual(try Data(contentsOf: corruptURL), sentinel, "Corrupt prior file must not be overwritten on error")
    }

    func testHistoryStoreUpdateClearsStaleSegmentsOnDictationEdit() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vokel-stale-segs-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let store = HistoryStore(fileURL: tmpDir.appendingPathComponent("history.json"), recordingsDirectory: tmpDir)
        let rec = DictationRecord(
            kind: .dictation,
            text: "Ancien texte confidentiel.",
            languageCode: "fr",
            engineUsed: "Imported",
            audioDurationSeconds: 5,
            processingSeconds: 0,
            segments: [MeetingSegment(timestamp: 0, text: "Ancien texte confidentiel.", languageCode: "fr")]
        )
        XCTAssertTrue(store.append(rec))
        store.update(id: rec.id, text: "Nouveau texte nettoyé.")
        let updated = try XCTUnwrap(store.record(for: rec.id))
        XCTAssertEqual(updated.text, "Nouveau texte nettoyé.")
        XCTAssertNil(updated.segments, "Editing dictation text must invalidate stale timed segments")

        // Transactional append rollback: if persist() fails (e.g., unwritable/missing parent directory),
        // append returns false, rolls back records, and NEVER deletes evicted dictation audio files.
        let unwriteableHistoryURL = tmpDir.appendingPathComponent("missing-parent-dir/history.json")
        let sentinelAudio = tmpDir.appendingPathComponent("keep.m4a")
        try Data("audio".utf8).write(to: sentinelAudio)
        let rollbackStore = HistoryStore(fileURL: unwriteableHistoryURL, recordingsDirectory: tmpDir)
        let ok = rollbackStore.append(DictationRecord(
            kind: .dictation,
            text: "Will fail persist",
            languageCode: "fr",
            engineUsed: "TinyASR",
            audioDurationSeconds: 1,
            processingSeconds: 0.1,
            audioFilename: "keep.m4a"
        ))
        XCTAssertFalse(ok, "append() must return false when atomic persist fails")
        XCTAssertTrue(rollbackStore.records.isEmpty, "Failed append() must roll back in-memory records")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinelAudio.path))
    }
}
