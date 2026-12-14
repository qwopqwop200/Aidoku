import CoreGraphics
import Foundation

/// S2b: joins detector fragments of one text column or row. Candidate pairs (stacked along one axis, loosely
/// aligned) are scored by a logistic pair model on 22 scale-free features; greedy, most probable join first,
/// re-scoring the merged line, while the probability is at least the model's threshold.
enum PipelineLineAssembly {
    /// Maximum along-axis gap of the hand rule (`joinGap`, a model feature), in thinner thicknesses.
    static var maximumGap: CGFloat { PipelineTuning.current.assemblyMaximumGap }
    /// Minimum cross-axis overlap of the hand rule, in units of the thinner fragment's thickness.
    static var minimumOverlap: CGFloat { PipelineTuning.current.assemblyMinimumOverlap }
    /// Hand rule: maximum thickness ratio between the two fragments.
    static let maximumRatio: CGFloat = 1.8
    /// Hand rule: a fragment joins along an axis only when `length * aspect >= thickness`.
    static let aspect: CGFloat = 1.25
    /// Hand rule: maximum along-axis overlap, in units of the shorter fragment's length.
    static let nesting: CGFloat = 0.5
    /// A fragment belongs to the balloon covering at least this share of it.
    static let balloonInside: CGFloat = 0.5
    /// A fragment outside every balloon joins a balloon member only with this share inside it.
    static let balloonOutside: CGFloat = 0.15
    static var balloonMinimumScore: Float { PipelineLayoutRegion.balloonFloor }
    /// RF text regions at or above this score feed the shared-text-region feature.
    static let textMinimumScore: Float = 0.3

    /// Candidate gate limits (`bestAxis`), looser than the hand rule's.
    static let gateRatio: CGFloat = 5
    static let gateGap: CGFloat = 3
    static let gateOverlap: CGFloat = 0.3
    static let gateNesting: CGFloat = 1
    static let gateAspect: CGFloat = 4

    /// Paragraph break (`paragraphBreak`): two paragraphs set side by side and offset share one column, so the
    /// last column of one and the first of the other are collinear. Distances in units of the pair's thinner
    /// thickness: neighbours count within `breakReach` across, a column starts level with the later piece within
    /// `breakLevel`, that column is at most `breakNear` away, and both pieces are at least `breakLength` long.
    static let breakReach: CGFloat = 1.2
    static let breakLevel: CGFloat = 1.5
    static let breakNear: CGFloat = 0.8
    static let breakLength: CGFloat = 2

    /// Logistic pair model (Resources/Translation/PipelineLineJoin.json, fit on TRAIN pages against GT line labels by
    /// Scripts/pipeline/tools/retrain/assembly/train.py): standardized features in `features` order, joined while
    /// the pair probability is at least `threshold`.
    struct Model: Decodable, Sendable {
        let features: [String]
        let threshold: Double
        let mean: [Double]
        let scale: [Double]
        let weights: [Double]
        let bias: Double
    }

    static let model: Model? = PipelineResource.decoded("PipelineLineJoin")

    /// The joined lines (the input unchanged without the model file).
    static func assemble(_ lines: [PipelineLine], layout: [PipelineLayoutRegion]) -> [PipelineLine] {
        guard lines.count > 1, let model else { return lines }
        let balloons = layout.filter {
            $0.kind == .balloon && $0.score >= balloonMinimumScore && !$0.bounds.isEmpty
        }.map(\.bounds)
        let texts = layout.filter { $0.kind == .text && $0.score >= textMinimumScore }.map(\.bounds)
        // A merge keeps the lower id; admissible pairs are cached and only the merged item's are
        // rescored, giving the quadratic rescan's (1 - p, i, j) choice.
        var items = lines.enumerated().map { index, line in
            Item(line: line, owner: owner(line.bounds, balloons),
                 flags: [line.vertical], scores: [Double(line.detectionScore)], members: [index])
        }
        let fragments = lines.map(\.bounds)
        var alive = [Bool](repeating: true, count: items.count)
        var pairs: [Pair] = []
        func admissible(_ i: Int, _ j: Int) -> Pair? {
            guard let (p, vertical) = probability(model, items[i], items[j], balloons, texts), p >= model.threshold,
                  !paragraphBreak(items[i], items[j], vertical: vertical, fragments: fragments) else { return nil }
            return Pair(gap: 1 - p, i: i, j: j)
        }
        for i in items.indices {
            for j in (i + 1)..<items.count {
                if let pair = admissible(i, j) { pairs.append(pair) }
            }
        }
        while var best = pairs.first {
            for pair in pairs.dropFirst() where pair.precedes(best) { best = pair }
            let a = items[best.i], b = items[best.j]
            let box = a.line.bounds.union(b.line.bounds)
            var merged = a.line
            merged.polygon = PipelineRemovalMask.corners(box)
            merged.bounds = box
            merged.vertical = box.height >= box.width
            merged.detectionScore = max(a.line.detectionScore, b.line.detectionScore)
            items[best.i] = Item(line: merged, owner: owner(box, balloons),
                                 flags: a.flags + b.flags, scores: a.scores + b.scores, members: a.members + b.members)
            alive[best.j] = false
            pairs.removeAll { $0.i == best.i || $0.j == best.i || $0.i == best.j || $0.j == best.j }
            for other in items.indices where alive[other] && other != best.i {
                let pair = other < best.i ? admissible(other, best.i) : admissible(best.i, other)
                if let pair { pairs.append(pair) }
            }
        }
        return items.indices.filter { alive[$0] }.map { items[$0].line }
    }

    private struct Pair {
        var gap: Double
        var i: Int
        var j: Int

        /// The rescan's order: smaller gap first, then lower i, then lower j.
        func precedes(_ other: Pair) -> Bool { (gap, i, j) < (other.gap, other.i, other.j) }
    }

    private struct Item {
        var line: PipelineLine
        var owner: Int?
        /// Detector `vertical` flags and scores of the fragments joined so far.
        var flags: [Bool]
        var scores: [Double]
        /// Indices of the input fragments joined so far.
        var members: [Int]
    }

    /// Join probability of `a` (lower id) and `b` and the gate axis (vertical), nil outside the candidate gate.
    private static func probability(_ model: Model, _ a: Item, _ b: Item, _ balloons: [CGRect],
                                    _ texts: [CGRect]) -> (Double, Bool)? {
        guard let f = features(a, b, balloons, texts) else { return nil }
        var z = 0.0
        for k in f.indices { z += (f[k] - model.mean[k]) / model.scale[k] * model.weights[k] }
        z += model.bias
        return (1 / (1 + exp(-z)), f[0] == 1)
    }

    /// True when `x` and `y` are the last column of one paragraph and the first of another set beside it and
    /// offset (a staircase): on one side a neighbouring column starts level with the later piece and nothing sits
    /// beside the earlier piece, and on the other side nothing sits beside the later piece. Neighbours are the
    /// other input `fragments` (any orientation) within `breakReach` across the pair.
    private static func paragraphBreak(_ x: Item, _ y: Item, vertical v: Bool, fragments: [CGRect]) -> Bool {
        func start(_ r: CGRect) -> CGFloat { v ? r.minY : r.minX }
        func end(_ r: CGRect) -> CGFloat { v ? r.maxY : r.maxX }
        func low(_ r: CGRect) -> CGFloat { v ? r.minX : r.minY }
        func high(_ r: CGRect) -> CGFloat { v ? r.maxX : r.maxY }
        let a = x.line.bounds, b = y.line.bounds
        let (u, l) = start(a) <= start(b) ? (a, b) : (b, a)
        let t = min(high(u) - low(u), high(l) - low(l))
        guard t > 0 else { return false }
        let lo = min(low(u), low(l)), hi = max(high(u), high(l))
        let members = Set(x.members + y.members)
        var sides: [[(distance: CGFloat, box: CGRect)]] = [[], []]
        for (index, box) in fragments.enumerated() where !members.contains(index) {
            if high(box) > lo && low(box) < hi { continue }
            let before = high(box) <= lo
            let distance = (before ? lo - high(box) : low(box) - hi) / t
            if distance <= breakReach { sides[before ? 0 : 1].append((distance, box)) }
        }
        func occupied(_ side: [(distance: CGFloat, box: CGRect)], _ from: CGFloat, _ to: CGFloat) -> Bool {
            side.contains { min(end($0.box), to) - max(start($0.box), from) > 0 }
        }
        for s in 0..<2 {
            let near = sides[s], far = sides[1 - s]
            let level = near.filter {
                let thickness = high($0.box) - low($0.box)
                return abs(start($0.box) - start(l)) <= breakLevel * t && thickness > 0
                    && max(thickness, t) <= maximumRatio * min(thickness, t)
            }
            guard let closest = level.map(\.distance).min(),
                  !occupied(near, start(u), end(u)), !occupied(far, start(l), end(l)) else { continue }
            return closest <= breakNear && min(end(u) - start(u), end(l) - start(l)) / t >= breakLength
        }
        return false
    }

    /// Pair geometry on one axis: thicknesses, lengths, cross overlap and along gap.
    private struct Axis {
        let vertical: Bool
        let tA, tB, lA, lB, co, gap: CGFloat
        var t: CGFloat { min(tA, tB) }
        var normalizedGap: CGFloat { max(gap, 0) / t }

        init(_ a: CGRect, _ b: CGRect, vertical: Bool) {
            self.vertical = vertical
            tA = vertical ? a.width : a.height
            tB = vertical ? b.width : b.height
            lA = vertical ? a.height : a.width
            lB = vertical ? b.height : b.width
            co = vertical ? min(a.maxX, b.maxX) - max(a.minX, b.minX) : min(a.maxY, b.maxY) - max(a.minY, b.minY)
            gap = vertical ? max(a.minY, b.minY) - min(a.maxY, b.maxY) : max(a.minX, b.minX) - min(a.maxX, b.maxX)
        }
    }

    /// The axis with the smallest normalized gap among those inside the limits (thickness ratio, along gap and
    /// cross overlap in thinner thicknesses, along overlap in shorter lengths, `length * aspect >= thickness`).
    private static func bestAxis(_ a: CGRect, _ b: CGRect, ratio: CGFloat, gap: CGFloat, overlap: CGFloat,
                                 nesting: CGFloat, aspect: CGFloat) -> Axis? {
        var best: Axis?
        for vertical in [true, false] {
            let g = Axis(a, b, vertical: vertical), t = g.t
            guard t > 0, max(g.tA, g.tB) <= ratio * t, g.co >= overlap * t, g.gap <= gap * t,
                  g.gap >= -nesting * min(g.lA, g.lB), g.lA * aspect >= g.tA, g.lB * aspect >= g.tB
            else { continue }
            if best.map({ g.normalizedGap < $0.normalizedGap }) ?? true { best = g }
        }
        return best
    }

    /// The model's features on the gate axis with the smallest normalized gap: axis, thickness ratio, gap,
    /// cross overlap and offset, lengths, detector-flag agreement, scores, balloon relation, shared RF text
    /// region, the hand rule, fragment count, merged aspect and along overlap.
    private static func features(_ x: Item, _ y: Item, _ balloons: [CGRect], _ texts: [CGRect]) -> [Double]? {
        let a = x.line.bounds, b = y.line.bounds
        guard let g = bestAxis(a, b, ratio: gateRatio, gap: gateGap, overlap: gateOverlap, nesting: gateNesting,
                               aspect: gateAspect) else { return nil }
        let v = g.vertical
        let thick = max(g.tA, g.tB)
        let (thinLength, thickLength) = g.tA <= g.tB ? (g.lA, g.lB) : (g.lB, g.lA)
        let centreA = v ? (a.minX + a.maxX) / 2 : (a.minY + a.maxY) / 2
        let centreB = v ? (b.minX + b.maxX) / 2 : (b.minY + b.maxY) / 2
        let flags = x.flags + y.flags, scores = x.scores + y.scores
        let agree = Double(flags.filter { $0 == v }.count) / Double(flags.count)
        let relation: Double = switch (x.owner, y.owner) {
        case (nil, nil): 0
        case let (p?, q?): p == q ? 1 : 3
        default: 2
        }
        let layoutOK = layoutAllows(x, y, balloons)
        let shared = texts.map { min(coverage(a, $0), coverage(b, $0)) }.max() ?? 0
        let rule = joinGap(a, b) != nil && layoutOK
        let union = a.union(b)
        let length = v ? union.height : union.width, width = v ? union.width : union.height
        return [
            v ? 1 : 0, thick / g.t, g.gap / g.t, g.co / g.t, g.co / thick, abs(centreA - centreB) / g.t,
            thinLength / g.t, thickLength / thick, thinLength / thick,
            min(g.lA / g.tA, g.lB / g.tB), max(g.lA / g.tA, g.lB / g.tB),
            agree, scores.min() ?? 0, scores.max() ?? 0, relation, layoutOK ? 1 : 0, shared, rule ? 1 : 0,
            Double(flags.count), length / width, g.gap / thick, -g.gap / max(1e-9, min(g.lA, g.lB))
        ]
    }

    /// Normalized gap when `a` and `b` are fragments of one column or row by the hand rule, else nil.
    static func joinGap(_ a: CGRect, _ b: CGRect) -> CGFloat? {
        bestAxis(a, b, ratio: maximumRatio, gap: maximumGap, overlap: minimumOverlap, nesting: nesting,
                 aspect: aspect)?.normalizedGap
    }

    private static func layoutAllows(_ a: Item, _ b: Item, _ balloons: [CGRect]) -> Bool {
        switch (a.owner, b.owner) {
        case let (x?, y?): x == y
        case let (x?, nil): coverage(b.line.bounds, balloons[x]) >= balloonOutside
        case let (nil, y?): coverage(a.line.bounds, balloons[y]) >= balloonOutside
        case (nil, nil): true
        }
    }

    private static func owner(_ box: CGRect, _ balloons: [CGRect]) -> Int? {
        var best: Int?, bestCoverage: CGFloat = 0
        for (index, balloon) in balloons.enumerated() {
            let value = coverage(box, balloon)
            if value > bestCoverage {
                bestCoverage = value
                best = index
            }
        }
        return bestCoverage >= balloonInside ? best : nil
    }

    /// Share of `box`'s area inside `region` (shared with `PipelineParagraphGrouping`).
    static func coverage(_ box: CGRect, _ region: CGRect) -> CGFloat {
        guard box.width > 0, box.height > 0 else { return 0 }
        let width = max(0, min(box.maxX, region.maxX) - max(box.minX, region.minX))
        let height = max(0, min(box.maxY, region.maxY) - max(box.minY, region.minY))
        return width * height / (box.width * box.height)
    }
}
