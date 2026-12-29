import Foundation
import Observation

/// Local personal vocabulary store with ranking, decay, and correction extraction.
@Observable
final class VocabularyStore {
    struct Entry: Codable, Identifiable, Equatable {
        let term: String
        let manual: Bool
        var observations: Int
        var lastSeen: Date
        var repeats: Int = 0

        var id: String { term.lowercased() }
        var isEligible: Bool { manual || observations >= VocabularyStore.threshold }
    }

    static let hintLimit = 32
    static let threshold = 3

    private let defaults: UserDefaults
    private let key = "personalTerms.v2"
    private let learningKey = "learnCorrections"
    private let clock: () -> Date
    private let capacity: Int
    private var previousSource: [String: Int] = [:]

    private(set) var entries: [String: Entry] = [:]
    var learningEnabled: Bool {
        didSet { defaults.set(learningEnabled, forKey: learningKey) }
    }

    init(defaults: UserDefaults = .standard, capacity: Int = 2000, clock: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.capacity = capacity
        self.clock = clock
        self.learningEnabled = defaults.object(forKey: learningKey) as? Bool ?? true
        if let data = defaults.data(forKey: key),
           let decoded = try? PropertyListDecoder().decode([String: Entry].self, from: data) {
            entries = decoded
        }
    }

    private func persist() {
        if let data = try? PropertyListEncoder().encode(entries) {
            defaults.set(data, forKey: key)
        }
    }

    var sortedEntries: [Entry] {
        entries.values.sorted { a, b in
            if a.manual != b.manual { return a.manual }
            if a.isEligible != b.isEligible { return a.isEligible }
            return a.term.localizedCaseInsensitiveCompare(b.term) == .orderedAscending
        }
    }

    var activeCount: Int {
        entries.values.filter { $0.manual || (learningEnabled && $0.observations >= Self.threshold) }.count
    }

    private func importance(_ entry: Entry, at now: Date) -> Double {
        let age = max(0, now.timeIntervalSince(entry.lastSeen)) / 86400
        let distinctive = entry.term.dropFirst().contains(where: { $0.isUppercase }) || entry.term.count >= 10
        let evidence = log2(1 + Double(entry.observations)) + 0.25 * Double(min(4, entry.repeats))
        return (evidence + (distinctive ? 0.2 : 0)) * exp2(-age / 90)
    }

    func hints(for language: String, context: String = "") -> [String] {
        let learnedAllowed = learningEnabled && ["fr", "en"].contains(language.lowercased())
        let now = clock()
        let words = context.lowercased().split { $0.isWhitespace }.map {
            String($0).trimmingCharacters(in: CharacterSet(charactersIn: ".,:;!?()[]{}\"«»"))
        }
        var phrases = Set<String>()
        for i in words.indices {
            for end in (i + 1)...min(i + 3, words.count) {
                phrases.insert(words[i..<end].joined(separator: " "))
            }
        }
        var ranked: [(entry: Entry, score: Double)] = []
        for (id, entry) in entries where entry.manual || (learnedAllowed && entry.observations >= Self.threshold) {
            let boost = phrases.contains(id) ? 4.0 : 0
            ranked.append((entry, importance(entry, at: now) + boost))
        }
        ranked.sort { a, b in
            if a.entry.manual != b.entry.manual { return a.entry.manual }
            if a.score != b.score { return a.score > b.score }
            if a.entry.lastSeen != b.entry.lastSeen { return a.entry.lastSeen > b.entry.lastSeen }
            return a.entry.term < b.entry.term
        }
        return ranked.prefix(Self.hintLimit).map { $0.entry.term }
    }

    enum AddError: LocalizedError {
        case invalid, full, duplicate
        var errorDescription: String? {
            switch self {
            case .invalid: return L10n.tr("error.vocab.invalid")
            case .duplicate: return L10n.tr("error.vocab.duplicate")
            case .full: return L10n.tr("error.vocab.full")
            }
        }
    }

    private func makeRoom(for id: String, at now: Date) -> Bool {
        guard entries[id] == nil, entries.count >= capacity else { return true }
        let candidates = entries.filter { !$0.value.manual }
        guard let victim = candidates.min(by: { a, b in
            let left = importance(a.value, at: now), right = importance(b.value, at: now)
            if left != right { return left < right }
            if a.value.lastSeen != b.value.lastSeen { return a.value.lastSeen < b.value.lastSeen }
            return a.key < b.key
        }) else { return false }
        entries.removeValue(forKey: victim.key)
        previousSource.removeValue(forKey: victim.key)
        return true
    }

    func addManual(_ input: String, replacing original: String? = nil) throws {
        let term = input.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard term.count <= 40, term.contains(where: { $0.isLetter || $0.isNumber }),
              term.rangeOfCharacter(from: .controlCharacters) == nil else { throw AddError.invalid }
        let id = term.lowercased(), now = clock()
        if let old = original?.lowercased() {
            guard entries[old] != nil else { throw AddError.invalid }
            guard old == id || entries[id] == nil else { throw AddError.duplicate }
            entries.removeValue(forKey: old)
            previousSource.removeValue(forKey: old)
        }
        guard makeRoom(for: id, at: now) else { throw AddError.full }
        entries[id] = Entry(term: term, manual: true, observations: 0, lastSeen: now)
        previousSource.removeValue(forKey: id)
        persist()
    }

    @discardableResult
    func record(_ term: String, source: String? = nil) -> Bool {
        guard learningEnabled else { return false }
        let id = term.lowercased(), now = clock()
        guard entries[id]?.manual != true else { return true }
        guard makeRoom(for: id, at: now) else { return false }
        var item = entries[id] ?? Entry(term: term, manual: false, observations: 0, lastSeen: now)
        item.observations += 1
        item.lastSeen = now
        if let source {
            let fingerprint = source.lowercased().hashValue
            if previousSource[id] == fingerprint { item.repeats += 1 }
            previousSource[id] = fingerprint
        }
        entries[id] = item
        persist()
        return true
    }

    func remove(_ term: String) {
        let id = term.lowercased()
        entries.removeValue(forKey: id)
        previousSource.removeValue(forKey: id)
        persist()
    }

    private static func protectedWords(_ text: String) -> [String] {
        let words = normalizeWords(text.replacingOccurrences(of: "’", with: "'"))
        return words.filter { $0.contains(where: \.isNumber) || $0.hasSuffix("n't") ||
            ["no", "not", "never", "cannot", "without", "none", "nothing", "zero", "one", "two",
             "three", "four", "five", "six", "seven", "eight", "nine", "ten", "hundred", "thousand",
             "million", "billion", "plus", "minus", "eleven", "twelve", "thirteen", "fourteen",
             "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty", "thirty", "forty",
             "fifty", "sixty", "seventy", "eighty", "ninety",
             "non", "pas", "jamais", "aucun", "aucune", "sans", "rien", "zéro", "un", "deux",
             "trois", "quatre", "cinq", "six", "sept", "huit", "neuf", "dix", "cent", "mille"].contains($0) }
    }

    struct Change: Equatable {
        let source: String
        let term: String
    }

    static func changes(original: String, edited: String) -> [Change] {
        func tokens(_ text: String) -> [String] {
            let edges = CharacterSet(charactersIn: ".,…:;!?()[]{}\"“”«»")
            return text.split(whereSeparator: { $0.isWhitespace }).map {
                String($0).trimmingCharacters(in: edges)
            }.filter { !$0.isEmpty }
        }
        let before = tokens(original), after = tokens(edited)
        guard !before.isEmpty, !after.isEmpty, before != after else { return [] }
        let sensitive: Set<String> = [
            "password", "passcode", "secret", "token", "credential", "apikey", "otp", "bearer",
            "mot", "passe", "confidentiel"
        ]
        for text in [original, edited] {
            let words = normalizeWords(text)
            let joined = words.joined(separator: " ")
            guard sensitive.intersection(["password", "passcode", "secret", "token", "credential", "apikey", "otp", "bearer"]).isDisjoint(with: words),
                  !joined.contains("api key"),
                  !joined.contains("mot de passe") else { return [] }
        }

        let diff = after.difference(from: before)
        var removed = IndexSet(), inserted = IndexSet()
        for edit in diff {
            switch edit {
            case .remove(let i, _, _): removed.insert(i)
            case .insert(let j, _, _): inserted.insert(j)
            }
        }
        let shared = before.count - removed.count
        if shared == 0 {
            guard before.count == 1 || before.joined().lowercased() == after.joined().lowercased() else { return [] }
        } else if shared * 3 < min(before.count, after.count) { return [] }

        var results = [Change]()
        var i = 0, j = 0
        while i < before.count || j < after.count {
            let oldStart = i, newStart = j
            while removed.contains(i) { i += 1 }
            while inserted.contains(j) { j += 1 }
            if let change = replacement(before[oldStart..<i], after[newStart..<j]) {
                results.append(change)
            }
            i += 1
            j += 1
        }
        if shared == 1 && results.count > 1 { return [] }
        return results
    }

    private static func replacement(_ old: ArraySlice<String>, _ new: ArraySlice<String>) -> Change? {
        guard (1...3).contains(old.count), (1...3).contains(new.count) else { return nil }
        let source = old.joined(separator: " ")
        let term = new.joined(separator: " ")
        func safeWord(_ word: String) -> Bool {
            word.contains(where: { $0.isLetter }) && word.count <= 30 &&
                word.allSatisfy { $0.isLetter || "-'’+#".contains($0) }
        }
        guard (2...40).contains(term.count), old.allSatisfy(safeWord), new.allSatisfy(safeWord),
              protectedWords(source) == protectedWords(term) else { return nil }
        if old.startIndex == 0, old.count == 1, new.count == 1,
           source.lowercased() == term.lowercased(), source.dropFirst() == term.dropFirst() {
            return nil
        }
        return Change(source: source, term: term)
    }
}
