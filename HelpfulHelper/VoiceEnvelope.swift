import Foundation

/// The loudness of the scheduled voice audio, by the time that it plays. Use it on the main thread.
struct VoiceEnvelope {
    private static let slice = 0.04
    private var points: [(time: Date, level: Double)] = []

    mutating func add(_ samples: [Int16], sampleRate: Double, startingAt start: Date) {
        let now = Date()
        points.removeAll { $0.time < now.addingTimeInterval(-1) }

        let count = Int(Self.slice * sampleRate)
        for offset in stride(from: 0, to: samples.count, by: count) {
            let part = samples[offset..<min(offset + count, samples.count)]
            let energy = part.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(part.count)
            let level = min(1, energy.squareRoot() / 6000)
            points.append((start.addingTimeInterval(Double(offset) / sampleRate), level))
        }
    }

    mutating func clear() {
        points = []
    }

    /// From 0 (silent) to 1 (loud).
    func level(at date: Date) -> Double {
        guard let next = points.firstIndex(where: { $0.time > date }) else {
            guard let last = points.last, date.timeIntervalSince(last.time) < Self.slice else { return 0 }
            return last.level
        }
        guard next > 0 else { return 0 }
        let (before, after) = (points[next - 1], points[next])
        let progress = date.timeIntervalSince(before.time) / max(after.time.timeIntervalSince(before.time), 0.001)
        return progress > 1 ? after.level : before.level + (after.level - before.level) * progress
    }
}
