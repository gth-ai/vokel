import Foundation
import FoundationModels

struct ContextualChange: Equatable, Sendable {
    let original: String
    let replacement: String
}

struct ContextualRefinementOutcome: Equatable, Sendable {
    let text: String
    let changes: [ContextualChange]

    var didChange: Bool { !changes.isEmpty }
}

enum ContextRefinerAvailability: Equatable, Sendable {
    case available
    case unavailable(String)

    var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }
}

protocol TextContextProposer: Sendable {
    func availability(for languageCode: String) -> ContextRefinerAvailability
    func proposeCorrection(for text: String, languageCode: String, vocabulary: [String]) async throws -> String
}

/// Uses Apple's built-in on-device FoundationModels LLM (iOS 26+, 0 MB app footprint, 100% local)
/// with neutral instructions and greedy decoding to fix only clear ASR homophone/phonetic slips.
@available(iOS 26.0, *)
actor AppleFoundationContextProposer: TextContextProposer {
    private nonisolated static func makeModel() -> SystemLanguageModel {
        SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
    }

    nonisolated func availability(for languageCode: String) -> ContextRefinerAvailability {
        let model = Self.makeModel()
        switch model.availability {
        case .available:
            let locale = Locale(identifier: languageCode)
            if model.supportsLocale(locale) {
                return .available
            }
            return .unavailable(L10n.tr("error.ai.unsupported_locale", languageCode.uppercased()))
        case .unavailable:
            return .unavailable(L10n.tr("error.ai.unavailable"))
        @unknown default:
            return .unavailable(L10n.tr("error.ai.unavailable"))
        }
    }

    func proposeCorrection(for text: String, languageCode: String, vocabulary: [String]) async throws -> String {
        let model = Self.makeModel()
        guard model.isAvailable else { return text }

        let instructions = """
        You are a strict speech-recognition proofreader.
        Task: Fix ONLY obvious homophone or phonetic speech-to-text errors (including split/merged homophones) using the overall sentence context (for example, in French: "le port" -> "le porc" when the sentence talks about food; "mon temps" -> "Moncton" when talking about cities near Dieppe).
        Strict rules:
        - NEVER rephrase, summarize, translate, or change style, register, or word order.
        - NEVER replace a word with a synonym that sounds different.
        - NEVER change numbers, dates, or negations.
        - If a word already fits the context, keep it verbatim.
        - Output ONLY the corrected text, with zero explanation, quotes, or prefix.
        """

        let session = LanguageModelSession(model: model, instructions: instructions)
        var prompt = "Language: \(languageCode)\n"
        if !vocabulary.isEmpty {
            prompt += "User terms (optional reference only): \(vocabulary.prefix(20).joined(separator: ", "))\n"
        }
        prompt += "Transcript:\n\(text)"

        let maxTokens = max(64, Int(Double(text.count) * 0.6) + 48)
        let options = GenerationOptions(
            samplingMode: .greedy,
            temperature: 0.0,
            maximumResponseTokens: maxTokens
        )
        let response = try await session.respond(to: prompt, options: options)
        return response.content.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Deterministic, domain-neutral safety verifier that surgically applies ONLY phonetically plausible
/// homophone/ASR corrections proposed by a language model, rejecting paraphrases, synonyms, and hallucinations.
enum ContextRefinementGuard {
    private struct WordToken {
        let leading: String
        let core: String
        let trailing: String
        let separatorAfter: String
    }

    private static let protectedSet: Set<String> = [
        // French negations & core numbers
        "ne", "n", "pas", "non", "jamais", "aucun", "aucune", "rien", "sans", "plus", "moins",
        "zero", "un", "une", "deux", "trois", "quatre", "cinq", "six", "sept", "huit", "neuf",
        "dix", "onze", "douze", "vingt", "trente", "quarante", "cinquante", "soixante", "cent", "mille",
        // English negations & core numbers
        "no", "not", "never", "none", "nothing", "without", "cannot", "cant", "dont", "doesnt",
        "didnt", "wont", "wouldnt", "shouldnt", "couldnt", "isnt", "arent", "wasnt", "werent",
        "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "hundred", "thousand", "million", "billion"
    ]

    /// Compares `original` and LLM `candidate`, and returns a surgically patched text containing ONLY
    /// verified phonetic/homophone fixes (preserving original wording & punctuation everywhere else).
    static func verifyAndApply(
        original: String,
        candidate rawCandidate: String,
        languageCode: String
    ) -> ContextualRefinementOutcome {
        let trimmedOrig = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCand = stripAccidentalQuotes(rawCandidate.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !trimmedOrig.isEmpty, !trimmedCand.isEmpty, trimmedOrig != trimmedCand else {
            return ContextualRefinementOutcome(text: original, changes: [])
        }

        // Reject obvious LLM chatter / multi-line explanations
        let lowerCand = trimmedCand.lowercased()
        let chatterPrefixes = ["voici ", "correction", "corrected", "transcript:", "here is ", "sure,", "bien sûr"]
        if chatterPrefixes.contains(where: { lowerCand.hasPrefix($0) }) {
            return ContextualRefinementOutcome(text: original, changes: [])
        }

        let origTokens = tokenize(original)
        let candTokens = tokenize(trimmedCand)
        guard !origTokens.isEmpty, !candTokens.isEmpty else {
            return ContextualRefinementOutcome(text: original, changes: [])
        }

        // Word-count sanity check: homophone correction preserves word count (allow at most 1-2 split/merge diffs)
        let countDiff = abs(origTokens.count - candTokens.count)
        guard countDiff <= 2, Double(countDiff) <= Double(origTokens.count) * 0.15 else {
            return ContextualRefinementOutcome(text: original, changes: [])
        }

        // Align on core word forms
        let origCores = origTokens.map { normalizeCore($0.core) }
        let candCores = candTokens.map { normalizeCore($0.core) }
        let diff = candCores.difference(from: origCores)

        var removed = IndexSet()
        var inserted = IndexSet()
        for step in diff {
            switch step {
            case .remove(let i, _, _): removed.insert(i)
            case .insert(let j, _, _): inserted.insert(j)
            }
        }

        // Reject broad rewrites (> 25% of words altered)
        let changedRatio = Double(removed.count) / Double(max(origTokens.count, 1))
        guard changedRatio <= 0.25 else {
            return ContextualRefinementOutcome(text: original, changes: [])
        }

        // Walk aligned spans and surgically replace ONLY verified phonetic/homophone pairs.
        var output = ""
        var appliedChanges: [ContextualChange] = []
        var i = 0
        var j = 0

        while i < origTokens.count || j < candTokens.count {
            let oldStart = i
            let newStart = j
            while removed.contains(i) { i += 1 }
            while inserted.contains(j) { j += 1 }

            let oldCount = i - oldStart
            let newCount = j - newStart

            if oldCount > 0 || newCount > 0 {
                if oldCount == 1 && newCount == 1 {
                    let origTok = origTokens[oldStart]
                    let candTok = candTokens[newStart]
                    if isSafeHomophoneReplacement(
                        original: origTok.core,
                        replacement: candTok.core,
                        languageCode: languageCode
                    ) {
                        let cased = preserveLeadingCaseIfAppropriate(original: origTok.core, replacement: candTok.core)
                        output += origTok.leading + cased + origTok.trailing + origTok.separatorAfter
                        if cased != origTok.core {
                            appliedChanges.append(ContextualChange(original: origTok.core, replacement: cased))
                        }
                    } else {
                        output += reconstruct(origTokens[oldStart..<i])
                    }
                } else if (oldCount == 1 && newCount == 2) || (oldCount == 2 && newCount == 1) {
                    // Allow phonetic split/merge like "peut être" <-> "peut-être" or "a près" <-> "après"
                    let origJoined = origTokens[oldStart..<i].map(\.core).joined()
                    let candJoined = candTokens[newStart..<j].map(\.core).joined()
                    let origText = origTokens[oldStart..<i].map(\.core).joined(separator: " ")
                    let candText = candTokens[newStart..<j].map(\.core).joined(separator: " ")
                    if !containsProtected(origText) && !containsProtected(candText)
                        && arePhoneticallyClose(origJoined, candJoined, languageCode: languageCode) {
                        let firstOrig = origTokens[oldStart]
                        let lastOrig = origTokens[i - 1]
                        let cased = preserveLeadingCaseIfAppropriate(original: origText, replacement: candText)
                        output += firstOrig.leading + cased + lastOrig.trailing + lastOrig.separatorAfter
                        appliedChanges.append(ContextualChange(original: origText, replacement: cased))
                    } else {
                        output += reconstruct(origTokens[oldStart..<i])
                    }
                } else {
                    // Pure insertion, pure deletion, or multi-word rewrite: always preserve original verbatim.
                    output += reconstruct(origTokens[oldStart..<i])
                }
            }

            if i < origTokens.count && j < candTokens.count {
                // Matched token (same normalized core): check if candidate fixed a diacritic (e.g. "ou" -> "où", "a" -> "à")
                let origTok = origTokens[i]
                let candTok = candTokens[j]
                if origTok.core != candTok.core,
                   origTok.core.lowercased() != candTok.core.lowercased(),
                   normalizeCore(origTok.core) == normalizeCore(candTok.core) {
                    let cased = preserveLeadingCaseIfAppropriate(original: origTok.core, replacement: candTok.core)
                    output += origTok.leading + cased + origTok.trailing + origTok.separatorAfter
                    if cased != origTok.core {
                        appliedChanges.append(ContextualChange(original: origTok.core, replacement: cased))
                    }
                } else {
                    output += origTok.leading + origTok.core + origTok.trailing + origTok.separatorAfter
                }
                i += 1
                j += 1
            }
        }

        if appliedChanges.isEmpty {
            return ContextualRefinementOutcome(text: original, changes: [])
        }
        return ContextualRefinementOutcome(text: output, changes: appliedChanges)
    }

    static func isSafeHomophoneReplacement(
        original: String,
        replacement: String,
        languageCode: String
    ) -> Bool {
        guard !original.isEmpty, !replacement.isEmpty else { return false }
        guard original.lowercased() != replacement.lowercased() else { return false }
        guard !containsProtected(original), !containsProtected(replacement) else { return false }
        // Never allow digits or control characters to be introduced/changed
        guard !original.contains(where: \.isNumber), !replacement.contains(where: \.isNumber) else { return false }
        return arePhoneticallyClose(original, replacement, languageCode: languageCode)
    }

    static func arePhoneticallyClose(_ a: String, _ b: String, languageCode: String) -> Bool {
        let na = normalizeCore(a)
        let nb = normalizeCore(b)
        guard !na.isEmpty, !nb.isEmpty else { return false }
        if na == nb { return true } // pure diacritic/apostrophe/case difference

        let lang = String(languageCode.prefix(2)).lowercased()
        let pa = phoneticSkeleton(na, language: lang)
        let pb = phoneticSkeleton(nb, language: lang)

        // Exact phonetic skeleton match (e.g. port/porc -> por, ver/verre/vert/vers -> ver, compte/conte -> k3t,
        // mer/mere/maire -> mer, their/there -> ter, see/sea -> se, meat/meet -> met, write/right -> rit)
        if !pa.isEmpty && pa == pb {
            return true
        }

        // Near-identical phonetic skeleton (distance 1 on words >= 3 chars with same initial sound,
        // or distance <= 2 on longer words >= 4 chars sharing the same opening syllable, e.g. "mon temps" -> "Moncton")
        let pDist = editDistance(Array(pa), Array(pb))
        if pDist == 1 && min(pa.count, pb.count) >= 3 && pa.first == pb.first {
            return true
        }
        if pDist <= 2 && min(pa.count, pb.count) >= 4 && pa.prefix(2) == pb.prefix(2) {
            return true
        }

        // Direct orthographic slip (1-char edit on words >= 4 chars with same initial letter, e.g. subtle inflection/ASR slip)
        let oDist = editDistance(Array(na), Array(nb))
        if oDist == 1 && min(na.count, nb.count) >= 4 && na.first == nb.first {
            return true
        }

        return false
    }

    /// Lightweight, rule-based phonetic skeleton for Latin-script languages (FR, EN, ES, DE, IT, PT).
    static func phoneticSkeleton(_ normalizedASCII: String, language: String) -> String {
        var s = normalizedASCII.filter { $0.isLetter }
        guard !s.isEmpty else { return "" }

        if language == "fr" {
            // Common French silent-letter and multi-grapheme equivalences (order matters: mpt before om/on)
            let frRules: [(String, String)] = [
                ("mpt", "nt"),
                ("eaux", "o"), ("eau", "o"), ("aux", "o"), ("au", "o"),
                ("oeu", "e"), ("eu", "e"),
                ("ain", "1"), ("ein", "1"), ("aim", "1"), ("eim", "1"), ("yn", "1"), ("ym", "1"), ("in", "1"), ("im", "1"), ("un", "1"),
                ("an", "2"), ("am", "2"), ("en", "2"), ("em", "2"),
                ("on", "3"), ("om", "3"),
                ("ou", "u"), ("oi", "wa"),
                ("ai", "e"), ("ei", "e"),
                ("ph", "f"), ("qu", "k"), ("ck", "k"), ("ch", "x"),
                ("gu", "g"), ("ge", "j"), ("gi", "ji"), ("gy", "ji"),
                ("ce", "se"), ("ci", "si"), ("cy", "si"), ("sc", "s"),
                ("gn", "n"),
                ("y", "i"), ("w", "v"), ("h", "")
            ]
            for (from, to) in frRules {
                s = s.replacingOccurrences(of: from, with: to)
            }
            s = s.replacingOccurrences(of: "c", with: "k")
            s = collapseDuplicates(s)
            // French silent word-final letters (port/porc, ver/verre/vert/vers, sang/sans/cent, mer/mère/maire)
            if s.count > 2 && s.hasSuffix("e") {
                s.removeLast()
            }
            while s.count > 2, let last = s.last, "dtszxpg".contains(last) {
                s.removeLast()
            }
            // Silent final c/k after r or nasal (porc -> por, blanc -> bl2, banc -> b2)
            if s.count > 2 && s.hasSuffix("k") {
                let prev = s[s.index(s.endIndex, offsetBy: -2)]
                if prev == "r" || prev == "1" || prev == "2" || prev == "3" {
                    s.removeLast()
                }
            }
            return collapseDuplicates(s)
        }

        if language == "en" {
            // Common English homophone equivalences (their/there, write/right, see/sea, meat/meet, know/no, pair/pear)
            if s.hasPrefix("kn") || s.hasPrefix("wr") || s.hasPrefix("gn") || s.hasPrefix("ps") {
                s.removeFirst()
            }
            let enRules: [(String, String)] = [
                ("ough", "o"), ("igh", "i"), ("eigh", "a"),
                ("ph", "f"), ("gh", ""), ("ck", "k"), ("qu", "kw"),
                ("ea", "e"), ("ee", "e"), ("ie", "e"), ("ei", "e"),
                ("ai", "a"), ("ay", "a"), ("ey", "e"),
                ("oa", "o"), ("ow", "o"), ("ou", "u"), ("oo", "u"),
                ("th", "t"), ("sh", "x"), ("ch", "x"),
                ("ce", "se"), ("ci", "si"), ("cy", "si"),
                ("y", "i"), ("h", "")
            ]
            for (from, to) in enRules {
                s = s.replacingOccurrences(of: from, with: to)
            }
            s = s.replacingOccurrences(of: "c", with: "k")
            s = collapseDuplicates(s)
            if s.count > 2 && s.hasSuffix("e") {
                s.removeLast()
            }
            return collapseDuplicates(s)
        }

        // General Latin phonetic folding (ES, DE, IT, PT)
        let generalRules: [(String, String)] = [
            ("ph", "f"), ("qu", "k"), ("ck", "k"), ("ll", "l"), ("ss", "s"),
            ("v", "b"), ("z", "s"), ("y", "i"), ("h", "")
        ]
        for (from, to) in generalRules {
            s = s.replacingOccurrences(of: from, with: to)
        }
        s = s.replacingOccurrences(of: "c", with: "k")
        return collapseDuplicates(s)
    }

    private static func collapseDuplicates(_ s: String) -> String {
        var out = ""
        var prev: Character?
        for c in s {
            if c != prev {
                out.append(c)
                prev = c
            }
        }
        return out
    }

    private static func normalizeCore(_ word: String) -> String {
        word.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .replacingOccurrences(of: "’", with: "'")
    }

    private static func containsProtected(_ text: String) -> Bool {
        let folded = normalizeCore(text)
        if folded.contains(where: \.isNumber) { return true }
        let pieces = folded.split { !$0.isLetter }.map(String.init)
        return pieces.contains { protectedSet.contains($0) }
    }

    private static func preserveLeadingCaseIfAppropriate(original: String, replacement: String) -> String {
        guard let origFirst = original.first, let repFirst = replacement.first else { return replacement }
        if origFirst.isUppercase && repFirst.isLowercase {
            return String(repFirst).uppercased() + replacement.dropFirst()
        }
        return replacement
    }

    private static func stripAccidentalQuotes(_ s: String) -> String {
        var out = s
        if (out.hasPrefix("\"") && out.hasSuffix("\"")) || (out.hasPrefix("«") && out.hasSuffix("»")) {
            out.removeFirst()
            out.removeLast()
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func tokenize(_ text: String) -> [WordToken] {
        var tokens: [WordToken] = []
        let chars = Array(text)
        var idx = 0
        let edgePunct = CharacterSet(charactersIn: ".,…:;!?()[]{}\"“”«»")

        while idx < chars.count {
            let wordStart = idx
            while idx < chars.count && !chars[idx].isWhitespace {
                idx += 1
            }
            let rawWord = String(chars[wordStart..<idx])

            let sepStart = idx
            while idx < chars.count && chars[idx].isWhitespace {
                idx += 1
            }
            let separator = String(chars[sepStart..<idx])

            guard !rawWord.isEmpty else { continue }
            var leadCount = 0
            let wordChars = Array(rawWord)
            while leadCount < wordChars.count,
                  let scalar = wordChars[leadCount].unicodeScalars.first,
                  wordChars[leadCount].unicodeScalars.count == 1,
                  edgePunct.contains(scalar) {
                leadCount += 1
            }
            var trailCount = 0
            while trailCount < (wordChars.count - leadCount),
                  let scalar = wordChars[wordChars.count - 1 - trailCount].unicodeScalars.first,
                  wordChars[wordChars.count - 1 - trailCount].unicodeScalars.count == 1,
                  edgePunct.contains(scalar) {
                trailCount += 1
            }
            let leading = String(wordChars[0..<leadCount])
            let coreEnd = wordChars.count - trailCount
            let core = String(wordChars[leadCount..<coreEnd])
            let trailing = String(wordChars[coreEnd..<wordChars.count])

            tokens.append(WordToken(leading: leading, core: core, trailing: trailing, separatorAfter: separator))
        }
        return tokens
    }

    private static func reconstruct(_ slice: ArraySlice<WordToken>) -> String {
        slice.map { $0.leading + $0.core + $0.trailing + $0.separatorAfter }.joined()
    }
}

/// High-level coordinator combining Apple's on-device FoundationModels proposer with ContextRefinementGuard.
@MainActor
final class ContextualRefiner {
    private let proposer: any TextContextProposer

    init(proposer: (any TextContextProposer)? = nil) {
        if let proposer {
            self.proposer = proposer
        } else {
            self.proposer = AppleFoundationContextProposer()
        }
    }

    func availability(for languageCode: String) -> ContextRefinerAvailability {
        proposer.availability(for: languageCode)
    }

    func refine(
        text: String,
        languageCode: String,
        vocabulary: [String]
    ) async -> ContextualRefinementOutcome {
        let wordCount = text.split(whereSeparator: \.isWhitespace).count
        // Need at least a few words for meaningful context; cap very huge texts to last ~1200 chars safely
        guard wordCount >= 4, text.count <= 2000 else {
            return ContextualRefinementOutcome(text: text, changes: [])
        }
        guard proposer.availability(for: languageCode).isAvailable else {
            return ContextualRefinementOutcome(text: text, changes: [])
        }
        do {
            let candidate = try await proposer.proposeCorrection(
                for: text,
                languageCode: languageCode,
                vocabulary: vocabulary
            )
            return ContextRefinementGuard.verifyAndApply(
                original: text,
                candidate: candidate,
                languageCode: languageCode
            )
        } catch {
            return ContextualRefinementOutcome(text: text, changes: [])
        }
    }
}
