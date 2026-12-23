import Foundation

/// Connects one conversation to the memory of the people that Holly sees in it. Use it on the main thread.
final class ConversationMemory {
    private let store = MemoryStore.shared
    private let apiKey: String
    private var conversation: String?
    private var lastSeen: [String: Date] = [:]

    init(apiKey: String) {
        self.apiKey = apiKey
    }

    func start() {
        let id = UUID().uuidString
        conversation = id
        lastSeen = [:]
        store.startConversation(id)
    }

    func add(_ text: String, by speaker: String, at date: Date) {
        guard let conversation, !text.isEmpty else { return }
        store.addLine(text, by: speaker, at: date, to: conversation)
    }

    /// Returns what Holly must know about the people that she did not see before in this conversation.
    func saw(_ names: Set<String>) -> [String] {
        guard let conversation else { return [] }
        let new = names.filter { lastSeen[$0] == nil }.sorted()
        for name in names { lastSeen[name] = Date() }
        return new.flatMap { name in
            store.addPerson(name, to: conversation)
            return notes(about: name)
        }
    }

    func didSeeRecently(_ name: String) -> Bool {
        lastSeen.contains { $0.key.caseInsensitiveCompare(name) == .orderedSame && Date().timeIntervalSince($0.value) < 30 }
    }

    /// Everything about one person, with the numbers that forgetMemory needs.
    func report(about name: String) -> String {
        let facts = store.facts(about: name).map { "\($0.id): \($0.text) (\(Self.day($0.date)))" }
        let talks = earlierConversations(with: name)
        return """
            Facts about \(name), with their numbers:
            \(facts.isEmpty ? "none" : facts.joined(separator: "\n"))
            Conversations of the last day:
            \(talks.isEmpty ? "none" : talks)
            """
    }

    func forgetConversations(with name: String) {
        for talk in store.conversations(with: name) where talk.id != conversation { store.deleteConversation(talk.id) }
    }

    /// Saves lasting facts after the conversation, so Holly does not stop talking to do it.
    func finish() {
        guard let conversation else { return }
        self.conversation = nil
        let people = lastSeen.keys.filter { DBHelper.shared.getUserByName($0) != nil }.sorted()
        let transcript = store.text(of: conversation)
        guard !people.isEmpty, transcript.contains("Person:") else { return }
        Task.detached { [store, apiKey] in
            do {
                let known = people.flatMap { store.facts(about: $0) }.map { "\($0.person): \($0.text)" }
                let facts = try await MemoryWriter.newFacts(in: transcript, people: people, known: known, apiKey: apiKey)
                for fact in facts { _ = store.addFact(fact.fact, about: fact.person) }
                print("[Memory] Saved \(facts.count) facts after the conversation")
            } catch {
                print("[Memory] Could not save facts: \(error)")
            }
        }
    }

    private func notes(about name: String) -> [String] {
        var notes: [String] = []
        let facts = store.facts(about: name).map { "\($0.text) (\(Self.day($0.date)))" }
        if !facts.isEmpty {
            notes.append("Private facts about \(name), newest first: " + String(facts.joined(separator: " ").prefix(Self.noteLength)))
        }
        // The end of the last conversations is the most useful part.
        var talks = Substring(earlierConversations(with: name).suffix(Self.noteLength * 3))
        while !talks.isEmpty {
            notes.append("Private, from finished conversations with \(name): \(talks.prefix(Self.noteLength))")
            talks = talks.dropFirst(Self.noteLength)
        }
        print("[Memory] Recognized a person: \(facts.count) facts, \(notes.count) notes")
        return notes
    }

    /// The Live API accepts up to 500 tokens in one silent update.
    private static let noteLength = 1400

    private func earlierConversations(with name: String) -> String {
        store.conversations(with: name).filter { $0.id != conversation }.reversed()
            .map { "[\($0.date.formatted(date: .abbreviated, time: .shortened))]\n\($0.text)" }
            .joined(separator: "\n")
    }

    private static func day(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .omitted) }
}
