import PencilKit

/// One handwritten point, in the same layout as the MathWriting .inkml files: x, y and t in ms.
struct InkPoint: Sendable {
    var x: Double
    var y: Double
    var t: Double
}

/// One expression's ink: one array of points per stroke, in writing order.
typealias Ink = [[InkPoint]]

struct StrokeGroup {
    var strokeIndices: [Int]
    var bounds: CGRect
    var key: String          // shape + layout: reuses the model's reading when nothing changed
    var strokeKey: String    // which strokes these are: survives moving, changes when you erase/add
}

enum InkGrouping {

    // MARK: Split the page into expressions, in reading order

    /// Strokes that are close together form one expression. Expressions are then ordered into
    /// rows (top → bottom), each row left → right. All of this comes from where the strokes
    /// are right now, so moving handwriting changes the order in the LaTeX/PDF.
    static func rows(in drawing: PKDrawing) -> [[StrokeGroup]] {
        let strokes = drawing.strokes
        let n = strokes.count
        guard n > 0 else { return [] }

        let rects = strokes.map(\.renderBounds)

        // Typical symbol size, used to decide what counts as "close".
        let sizes = rects.map { max($0.width, $0.height) }.sorted()
        // Size of a normal symbol. The upper quartile, so dots, subscripts and the
        // bars of "=" don't drag it down.
        let typical = max(sizes[(sizes.count * 3) / 4], 10)
        let gapX = typical * 2.0      // horizontal gap that still counts as one expression
        let gapY = typical * 0.5      // vertical gap: limits under Σ, fractions, dots on i and j

        // Union-find: join strokes whose padded bounding boxes overlap.
        var parent = Array(0..<n)
        func find(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
            return i
        }
        let padded = rects.map { $0.insetBy(dx: -gapX / 2, dy: -gapY / 2) }
        for i in 0..<n {
            for j in (i + 1)..<n where padded[i].intersects(padded[j]) {
                let a = find(i), b = find(j)
                if a != b { parent[b] = a }
            }
        }

        var clusters: [Int: [Int]] = [:]
        for i in 0..<n { clusters[find(i), default: []].append(i) }

        let groups: [StrokeGroup] = clusters.values.map { indices in
            let bounds = indices.map { rects[$0] }.reduce(CGRect.null) { $0.union($1) }
            return StrokeGroup(strokeIndices: indices.sorted(),
                               bounds: bounds,
                               key: groupKey(indices, strokes: strokes, origin: bounds.origin),
                               strokeKey: identityKey(indices, strokes: strokes))
        }

        // Rows: an expression joins a row if its vertical centre falls inside that row.
        var rows: [[StrokeGroup]] = []
        var rowSpans: [ClosedRange<CGFloat>] = []
        for g in groups.sorted(by: { $0.bounds.minY < $1.bounds.minY }) {
            if let last = rowSpans.last, last.contains(g.bounds.midY) {
                rows[rows.count - 1].append(g)
                rowSpans[rowSpans.count - 1] = min(last.lowerBound, g.bounds.minY)...max(last.upperBound, g.bounds.maxY)
            } else {
                rows.append([g])
                rowSpans.append(g.bounds.minY...g.bounds.maxY)
            }
        }
        return rows.map { $0.sorted { $0.bounds.minX < $1.bounds.minX } }
    }

    // MARK: Ink for the model

    /// Points in page coordinates, strokes in the order they were written, t in ms from
    /// the first stroke, the same layout as the training data.
    static func ink(for indices: [Int], in drawing: PKDrawing) -> Ink {
        let strokes = indices.map { drawing.strokes[$0] }
            .sorted { $0.path.creationDate < $1.path.creationDate }
        guard let t0 = strokes.first?.path.creationDate else { return [] }

        return strokes.map { stroke in
            let start = stroke.path.creationDate.timeIntervalSince(t0)
            return stroke.path.interpolatedPoints(by: .distance(2)).map { p in
                let loc = p.location.applying(stroke.transform)
                return InkPoint(x: loc.x, y: loc.y, t: (start + p.timeOffset) * 1000)
            }
        }
    }

    /// Writes ink as InkML, handy for checking that your Python preprocessing sees the same
    /// thing the app sends to the model.
    static func inkML(_ ink: Ink) -> String {
        var s = #"<ink xmlns="http://www.w3.org/2003/InkML">"# + "\n"
        for (i, stroke) in ink.enumerated() {
            let pts = stroke.map { String(format: "%.2f %.2f %.1f", $0.x, $0.y, $0.t) }.joined(separator: ",")
            s += #"  <trace id="\#(i)">\#(pts)</trace>"# + "\n"
        }
        return s + "</ink>\n"
    }

    // MARK: Stable keys (used to reuse results when nothing about an expression changed)

    /// The key stays the same when an expression is moved as a whole, and changes when strokes
    /// are added, removed, or moved relative to each other.
    private static func groupKey(_ indices: [Int], strokes: [PKStroke], origin: CGPoint) -> String {
        var entries: [(UInt64, Int, Int)] = indices.map { i in
            let s = strokes[i]
            let first = s.path.first.map { $0.location.applying(s.transform) } ?? .zero
            return (strokeHash(s),
                    Int(((first.x - origin.x) / 4).rounded()),
                    Int(((first.y - origin.y) / 4).rounded()))
        }
        entries.sort { ($0.0, $0.1, $0.2) < ($1.0, $1.1, $1.2) }

        var h = FNV()
        for e in entries { h.add(Int(truncatingIfNeeded: e.0)); h.add(e.1); h.add(e.2) }
        return String(h.value, radix: 16)
    }

    /// Identifies the exact strokes in an expression by when each was drawn (and its point count).
    /// Moving, lassoing or rotating never changes this; erasing or adding a stroke does.
    private static func identityKey(_ indices: [Int], strokes: [PKStroke]) -> String {
        let ids = indices.map { i -> (Int64, Int) in
            let path = strokes[i].path
            return (Int64((path.creationDate.timeIntervalSinceReferenceDate * 1000).rounded()), path.count)
        }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }

        var h = FNV()
        for (time, count) in ids { h.add(Int(time)); h.add(count) }
        return "s" + String(h.value, radix: 16)
    }

    /// Hash of a stroke's shape, unaffected by where it is on the page.
    private static func strokeHash(_ s: PKStroke) -> UInt64 {
        var h = FNV()
        guard let f = s.path.first?.location.applying(s.transform) else { return h.value }
        for p in s.path {
            let loc = p.location.applying(s.transform)
            h.add(Int((loc.x - f.x).rounded()))
            h.add(Int((loc.y - f.y).rounded()))
        }
        return h.value
    }
}

/// Small hash that gives the same result every launch (Swift's Hasher doesn't), so saved
/// recognitions can be found again after the app restarts.
private struct FNV {
    private(set) var value: UInt64 = 0xcbf2_9ce4_8422_2325
    mutating func add(_ v: Int) {
        var x = UInt64(bitPattern: Int64(v))
        for _ in 0..<8 {
            value ^= x & 0xff
            value = value &* 0x100_0000_01b3
            x >>= 8
        }
    }
}
