//
//  Util.swift
//  HelpfulHelper
//
//  Created by Sam Pullara on 11/5/24.
//
import Foundation

func calculateCosineSimilarity(embedding1: [Float], embedding2: [Float]) -> Double {
    var dotProduct: Double = 0
    var magnitude1: Double = 0
    var magnitude2: Double = 0

    let count = min(embedding1.count, embedding2.count)
    for i in 0..<count {
        let value1 = Double(embedding1[i])
        let value2 = Double(embedding2[i])
        dotProduct += value1 * value2
        magnitude1 += value1 * value1
        magnitude2 += value2 * value2
    }

    magnitude1 = sqrt(magnitude1)
    magnitude2 = sqrt(magnitude2)
    guard magnitude1 > 0, magnitude2 > 0 else { return 0 }
    return dotProduct / (magnitude1 * magnitude2)
}

func averageEmbeddings(_ embeddings: [[Float]]) -> [Float]? {
    guard !embeddings.isEmpty else { return nil }

    let embeddingSize = embeddings[0].count
    var averageValues = [Float](repeating: 0, count: embeddingSize)

    for embedding in embeddings {
        for i in 0..<embeddingSize {
            averageValues[i] += embedding[i]
        }
    }

    for i in 0..<embeddingSize {
        averageValues[i] /= Float(embeddings.count)
    }

    return normalizeEmbedding(averageValues)
}

func findClosestEmbedding(target: [Float], embeddings: [([Float], String)]) -> String? {
    guard !embeddings.isEmpty else { return nil }

    var closestDistance = Double.infinity
    var closestFilename: String?

    for (embedding, filename) in embeddings {
        let distance = calculateCosineSimilarity(embedding1: target, embedding2: embedding)
        if distance < closestDistance {
            closestDistance = distance
            closestFilename = filename
        }
    }

    return closestFilename
}

func normalizeEmbedding(_ embedding: [Float]) -> [Float] {
    let norm = sqrt(embedding.reduce(Float(0)) { $0 + $1 * $1 })
    guard norm > 0 else { return embedding }
    return embedding.map { $0 / norm }
}
