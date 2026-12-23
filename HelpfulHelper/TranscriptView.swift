import SwiftUI

final class TranscriptLog: ObservableObject {
    static let shared = TranscriptLog()

    struct Line: Identifiable {
        let id = UUID()
        let date = Date()
        let text: String
    }

    @Published private(set) var lines: [Line] = []

    func add(_ text: String) {
        lines.insert(Line(text: text), at: 0)
    }
}

struct TranscriptView: View {
    @ObservedObject private var log = TranscriptLog.shared

    var body: some View {
        List(log.lines) { line in
            VStack(alignment: .leading, spacing: 2) {
                Text(line.text)
                    .textSelection(.enabled)
                Text(line.date, style: .time)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .overlay {
            if log.lines.isEmpty {
                ContentUnavailableView("Nothing said yet", systemImage: "text.bubble")
            }
        }
        .navigationTitle("Transcription Log")
        .navigationBarTitleDisplayMode(.inline)
    }
}
