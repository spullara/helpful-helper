import SwiftUI

/// Shows what Holly remembers, and deletes it.
struct MemoryView: View {
    @State private var facts: [(person: String, facts: [MemoryStore.Fact])] = []
    @State private var conversations: [MemoryStore.Conversation] = []

    var body: some View {
        List {
            ForEach(facts, id: \.person) { person, facts in
                Section(person) {
                    ForEach(facts) { Text($0.text) }
                        .onDelete { offsets in
                            for offset in offsets { MemoryStore.shared.deleteFact(facts[offset].id) }
                            load()
                        }
                }
            }
            if !conversations.isEmpty {
                Section("Last day") {
                    ForEach(conversations) { conversation in
                        DisclosureGroup {
                            Text(conversation.text)
                                .font(.callout)
                                .textSelection(.enabled)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(conversation.people)
                                Text(conversation.date, format: .dateTime.weekday().hour().minute())
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onDelete { offsets in
                        for offset in offsets { MemoryStore.shared.deleteConversation(conversations[offset].id) }
                        load()
                    }
                }
            }
        }
        .overlay {
            if facts.isEmpty && conversations.isEmpty {
                ContentUnavailableView("Nothing saved yet", systemImage: "brain")
            }
        }
        .toolbar { EditButton() }
        .navigationTitle("Memory")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: load)
    }

    private func load() {
        facts = Dictionary(grouping: MemoryStore.shared.facts(), by: \.person)
            .map { (person: $0.key, facts: $0.value) }
            .sorted { $0.person < $1.person }
        conversations = MemoryStore.shared.conversations()
    }
}
