import CoreML

protocol MathRecognizer: Sendable {
    /// Ink of one expression → LaTeX.
    func recognize(_ ink: Ink) async throws -> String
}

/// Used until a trained model is in the app, so the rest of the app can be built and tested.
struct PlaceholderRecognizer: MathRecognizer {
    func recognize(_ ink: Ink) async throws -> String {
        #"\text{[\#(ink.count) strokes]}"#
    }
}

/// Runs the trained model. Expects these in the app bundle:
///   MathInk.mlpackage  input  "points": Float32 [1, N, 4] (dx, dy, dt, penUp), N flexible up to 1024
///                      output "logits": [1, T, V] (CTC, blank = index 0)
///   vocab.txt          one LaTeX token per line; line i is token i, line 0 is the blank
/// The Python training code must use exactly the same features (see `features`).
final class CoreMLMathRecognizer: MathRecognizer, @unchecked Sendable {
    static let maxPoints = 1024

    private let model: MLModel
    private let vocab: [String]

    init?(modelName: String = "MathInk", vocabName: String = "vocab") {
        guard let modelURL = Bundle.main.url(forResource: modelName, withExtension: "mlmodelc"),
              let vocabURL = Bundle.main.url(forResource: vocabName, withExtension: "txt"),
              let text = try? String(contentsOf: vocabURL, encoding: .utf8) else { return nil }

        let config = MLModelConfiguration()
        config.computeUnits = .all   // Neural Engine if the iPad has one, else GPU/CPU
        guard let model = try? MLModel(contentsOf: modelURL, configuration: config) else { return nil }

        self.model = model
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while lines.last == "" { lines.removeLast() }
        self.vocab = lines
    }

    func recognize(_ ink: Ink) async throws -> String {
        let feats = Self.features(ink)
        guard !feats.isEmpty else { return "" }

        let input = try MLMultiArray(shape: [1, NSNumber(value: feats.count), 4], dataType: .float32)
        let ptr = input.dataPointer.bindMemory(to: Float.self, capacity: feats.count * 4)
        for (i, f) in feats.enumerated() {
            for k in 0..<4 { ptr[i * 4 + k] = f[k] }
        }

        let output = try await model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["points": input]))
        guard let logits = output.featureValue(for: "logits")?.multiArrayValue else { return "" }
        return decodeCTC(logits)
    }

    /// Features per point: (dx, dy, dt in seconds, penUp). Coordinates are scaled so the
    /// expression is 1 unit tall. penUp is 1 on the last point of each stroke.
    static func features(_ ink: Ink) -> [[Float]] {
        let all = ink.flatMap { $0 }
        guard let minY = all.map(\.y).min(), let maxY = all.map(\.y).max() else { return [] }
        let h = max(maxY - minY, 1)

        var rows: [[Float]] = []
        var prev: InkPoint?
        for stroke in ink {
            for (i, p) in stroke.enumerated() {
                let dx = prev.map { (p.x - $0.x) / h } ?? 0
                let dy = prev.map { (p.y - $0.y) / h } ?? 0
                let dt = prev.map { (p.t - $0.t) / 1000 } ?? 0
                let penUp: Float = i == stroke.count - 1 ? 1 : 0
                rows.append([Float(dx), Float(dy), Float(dt), penUp])
                prev = p
            }
        }
        // Too long: keep evenly spaced points, always keeping pen-up points.
        if rows.count > maxPoints {
            let step = Double(rows.count) / Double(maxPoints)
            var kept: [[Float]] = []
            var acc: [Float] = [0, 0, 0, 0]
            var next = 0.0
            for (i, r) in rows.enumerated() {
                acc[0] += r[0]; acc[1] += r[1]; acc[2] += r[2]
                acc[3] = max(acc[3], r[3])
                if Double(i) >= next {
                    kept.append(acc)
                    acc = [0, 0, 0, 0]
                    next += step
                }
            }
            rows = Array(kept.prefix(maxPoints))
        }
        return rows
    }

    /// Greedy CTC: best token at each step, merge repeats, drop blanks.
    private func decodeCTC(_ logits: MLMultiArray) -> String {
        let shape = logits.shape.map(\.intValue)      // [1, T, V]
        guard shape.count == 3 else { return "" }
        let (steps, classes) = (shape[1], shape[2])

        var tokens: [String] = []
        var last = -1
        for t in 0..<steps {
            var best = 0
            var bestScore = -Float.greatestFiniteMagnitude
            for v in 0..<classes {
                let s = logits[[0, NSNumber(value: t), NSNumber(value: v)]].floatValue
                if s > bestScore { bestScore = s; best = v }
            }
            if best != last && best != 0 && best < vocab.count {
                tokens.append(vocab[best])
            }
            last = best
        }
        // Spaces between tokens are harmless in math mode and stop "\alpha x" becoming "\alphax".
        return tokens.joined(separator: " ")
    }
}
