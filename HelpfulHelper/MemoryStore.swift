import Foundation
import SQLite3

/// Keeps facts about people, and the conversations of the last day, on the phone.
final class MemoryStore {
    static let shared = MemoryStore()

    struct Fact: Identifiable {
        let id: Int64
        let person: String
        let text: String
        let date: Date
    }

    struct Conversation: Identifiable {
        let id: String
        let date: Date
        let people: String
        let text: String
    }

    private static let conversationLifetime: TimeInterval = 24 * 60 * 60
    private let db = DBHelper.shared.db

    private init() {
        run("CREATE TABLE IF NOT EXISTS facts (id INTEGER PRIMARY KEY, user_id INTEGER, text TEXT, created_at REAL)")
        run("CREATE TABLE IF NOT EXISTS conversations (id TEXT PRIMARY KEY, started_at REAL)")
        run("CREATE TABLE IF NOT EXISTS conversation_people (conversation_id TEXT, user_id INTEGER, PRIMARY KEY (conversation_id, user_id))")
        run("CREATE TABLE IF NOT EXISTS conversation_lines (id INTEGER PRIMARY KEY, conversation_id TEXT, speaker TEXT, text TEXT, spoken_at REAL)")
        deleteOldConversations()
    }

    // MARK: - Facts

    func facts(about person: String? = nil) -> [Fact] {
        run("""
            SELECT f.id, u.name, f.text, f.created_at FROM facts f JOIN users u ON u.id = f.user_id
            WHERE ?1 = '' OR u.name = ?1 COLLATE NOCASE ORDER BY u.name, f.created_at DESC
            """, person ?? "").compactMap { row in
            Int64(row[0]).map { Fact(id: $0, person: row[1], text: row[2], date: Self.date(row[3])) }
        }
    }

    /// Returns false if nobody is saved with this name.
    func addFact(_ text: String, about person: String) -> Bool {
        guard let user = DBHelper.shared.getUserByName(person) else { return false }
        guard !facts(about: person).contains(where: { $0.text.caseInsensitiveCompare(text) == .orderedSame }) else { return true }
        run("INSERT INTO facts (user_id, text, created_at) VALUES (?, ?, ?)", user.id, text, Date().timeIntervalSince1970)
        return true
    }

    func deleteFact(_ id: Int64) {
        run("DELETE FROM facts WHERE id = ?", id)
    }

    // MARK: - Conversations

    func startConversation(_ id: String) {
        deleteOldConversations()
        run("INSERT INTO conversations (id, started_at) VALUES (?, ?)", id, Date().timeIntervalSince1970)
    }

    func addLine(_ text: String, by speaker: String, at date: Date, to conversation: String) {
        run("INSERT INTO conversation_lines (conversation_id, speaker, text, spoken_at) VALUES (?, ?, ?, ?)",
            conversation, speaker, text, date.timeIntervalSince1970)
    }

    func addPerson(_ name: String, to conversation: String) {
        guard let user = DBHelper.shared.getUserByName(name) else { return }
        run("INSERT OR IGNORE INTO conversation_people (conversation_id, user_id) VALUES (?, ?)", conversation, user.id)
    }

    func text(of conversation: String) -> String {
        run("SELECT speaker, text FROM conversation_lines WHERE conversation_id = ? ORDER BY spoken_at", conversation)
            .map { "\($0[0]): \($0[1])" }
            .joined(separator: "\n")
    }

    /// The conversations of the last day, newest first. Only those in which Holly recognized somebody.
    func conversations(with person: String? = nil) -> [Conversation] {
        run("""
            SELECT c.id, c.started_at, GROUP_CONCAT(DISTINCT u.name) FROM conversations c
            JOIN conversation_people p ON p.conversation_id = c.id JOIN users u ON u.id = p.user_id
            WHERE c.started_at > ?1 GROUP BY c.id
            HAVING ?2 = '' OR SUM(u.name = ?2 COLLATE NOCASE) > 0
            ORDER BY c.started_at DESC
            """, Self.oldestDate, person ?? "").map { row in
            Conversation(id: row[0], date: Self.date(row[1]), people: row[2].replacingOccurrences(of: ",", with: ", "), text: text(of: row[0]))
        }.filter { !$0.text.isEmpty }
    }

    func deleteConversation(_ id: String) {
        run("DELETE FROM conversation_lines WHERE conversation_id = ?", id)
        run("DELETE FROM conversation_people WHERE conversation_id = ?", id)
        run("DELETE FROM conversations WHERE id = ?", id)
    }

    /// Also deletes conversations in which Holly recognized nobody, because no one can use them.
    func deleteOldConversations() {
        let old = run("""
            SELECT id FROM conversations WHERE started_at <= ? OR id NOT IN (SELECT conversation_id FROM conversation_people)
            """, Self.oldestDate)
        for row in old { deleteConversation(row[0]) }
    }

    // MARK: - SQLite

    private static var oldestDate: TimeInterval { Date().timeIntervalSince1970 - conversationLifetime }

    private static func date(_ value: String) -> Date { Date(timeIntervalSince1970: Double(value) ?? 0) }

    @discardableResult
    private func run(_ sql: String, _ values: Any...) -> [[String]] {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            print("[Memory] SQL error: \(String(cString: sqlite3_errmsg(db)))")
            return []
        }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case let value as Int64: sqlite3_bind_int64(statement, position, value)
            case let value as Double: sqlite3_bind_double(statement, position, value)
            default: sqlite3_bind_text(statement, position, "\(value)", -1, copy)
            }
        }
        var rows: [[String]] = []
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            rows.append((0..<sqlite3_column_count(statement)).map { column in
                sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
            })
            status = sqlite3_step(statement)
        }
        if status != SQLITE_DONE { print("[Memory] SQL error: \(String(cString: sqlite3_errmsg(db)))") }
        return rows
    }
}
