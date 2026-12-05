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

/// Runs the model trained by MathInk_training.ipynb. Expects in the app bundle:
///   MathInk.mlpackage  input  "points": Float32 [1, N, 6] (x, y, dx, dy, dt, penUp), N = 1...1024
///                      output "logits": [1, ceil(N/2), V]   (CTC, blank = index 0)
///   vocab.txt          one LaTeX token per line; line i is token i, line 0 is the blank
final class CoreMLMathRecognizer: MathRecognizer, @unchecked Sendable {
    // These three numbers and `features` MUST match mathink_data.py.
    static let maxPoints = 1024
    static let minStep = 0.08
    static let maxDT = 2.0

    private let model: MLModel
    private let vocab: [String]

    init?(modelName: String = "MathInk", vocabName: String = "vocab") {
        guard let modelURL = Bundle.main.url(forResource: modelName, withExtension: "mlmodelc"),
              let vocabURL = Bundle.main.url(forResource: vocabName, withExtension: "txt"),
              let text = try? String(contentsOf: vocabURL, encoding: .utf8) else { return nil }

        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine   // Neural Engine if the iPad has one, else GPU/CPU
        guard let model = try? MLModel(contentsOf: modelURL, configuration: config) else { return nil }

        self.model = model
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while lines.last == "" { lines.removeLast() }
        self.vocab = lines
    }

    func recognize(_ ink: Ink) async throws -> String {
        let feats = Self.features(ink)
        guard !feats.isEmpty else { return "" }

        let input = try MLMultiArray(shape: [1, NSNumber(value: feats.count), 6], dataType: .float32)
        let ptr = input.dataPointer.bindMemory(to: Float.self, capacity: feats.count * 6)
        for (i, f) in feats.enumerated() {
            for k in 0..<6 { ptr[i * 6 + k] = f[k] }
        }

        let output = try await model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["points": input]))
        guard let logits = output.featureValue(for: "logits")?.multiArrayValue else { return "" }
        return decodeCTC(logits)
    }

    // MARK: Features (mirror of mathink_data.features)

    private typealias P = (x: Double, y: Double, t: Double)

    /// Ink (x, y, t ms) → [N][6]: x, y, dx, dy, dt (s), penUp.
    /// Scaled to height 1 with the top-left at (0, 0), then resampled evenly along each stroke.
    static func features(_ ink: Ink) -> [[Float]] {
        let strokes = ink.filter { !$0.isEmpty }
        let all = strokes.flatMap { $0 }
        guard let minX = all.map(\.x).min(), let maxX = all.map(\.x).max(),
              let minY = all.map(\.y).min(), let maxY = all.map(\.y).max() else { return [] }
        let h = max(maxY - minY, 0.1 * (maxX - minX), 1e-6)

        let norm: [[P]] = strokes.map { s in
            s.map { (x: ($0.x - minX) / h, y: ($0.y - minY) / h, t: $0.t / 1000) }
        }
        var total = 0.0
        for s in norm where s.count > 1 {
            for i in 1..<s.count { total += hypot(s[i].x - s[i - 1].x, s[i].y - s[i - 1].y) }
        }
        let step = max(minStep, total / Double(max(maxPoints - 2 * norm.count, 1)))

        var pts: [P] = []
        var pen: [Float] = []
        for s in norm {
            let r = resample(s, step: step)
            pts += r
            pen += Array(repeating: 0, count: r.count - 1) + [1]
        }

        var out: [[Float]] = []
        out.reserveCapacity(min(pts.count, maxPoints))
        for i in pts.indices.prefix(maxPoints) {
            let p = pts[i]
            let q = i > 0 ? pts[i - 1] : p
            out.append([Float(p.x), Float(p.y),
                        Float(p.x - q.x), Float(p.y - q.y),
                        Float(min(max(p.t - q.t, 0), maxDT)),
                        pen[i]])
        }
        return out
    }

    /// Points every `step` along the stroke, from its first point, always ending at its last.
    private static func resample(_ raw: [P], step: Double) -> [P] {
        var s: [P] = []
        for p in raw {
            if let l = s.last, hypot(p.x - l.x, p.y - l.y) <= 1e-12 { continue }
            s.append(p)
        }
        guard s.count > 1 else { return s }

        var cum = [0.0]
        for i in 1..<s.count { cum.append(cum[i - 1] + hypot(s[i].x - s[i - 1].x, s[i].y - s[i - 1].y)) }
        let length = cum[cum.count - 1]

        var out: [P] = []
        var j = 0
        var k = 0
        while Double(k) * step < length {
            let target = Double(k) * step
            while cum[j + 1] < target { j += 1 }
            let f = (target - cum[j]) / (cum[j + 1] - cum[j])
            let a = s[j], b = s[j + 1]
            out.append((x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f, t: a.t + (b.t - a.t) * f))
            k += 1
        }
        out.append(s[s.count - 1])
        return out
    }

    // MARK: Decoding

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
        return Self.joinTokens(tokens)
    }

    /// Joins LaTeX tokens with no spaces ("\begin{matrix}", not "\begin { m a t r i x }"),
    /// except after a command followed by a letter, so "\alpha x" doesn't become "\alphax".
    static func joinTokens(_ tokens: [String]) -> String {
        var out = ""
        var prevIsCommand = false
        for tok in tokens {
            if prevIsCommand, let c = tok.first, c.isLetter { out += " " }
            out += tok
            prevIsCommand = tok.count > 1 && tok.hasPrefix("\\") && tok.dropFirst().allSatisfy(\.isLetter)
        }
        return out
    }
}
