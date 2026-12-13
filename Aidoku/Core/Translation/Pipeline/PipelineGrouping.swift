import CoreGraphics
import Foundation

// S4: recognized lines -> paragraph/balloon blocks (PipelineParagraphGrouping) in reading order
// (ReaderTranslationPanelOrder, mirrored for left-to-right; strips use bands only).

/// Downsampled 8-bit gray page for panel-gutter ordering (<= 768 px side).
struct PipelineGrayRaster: Sendable {
    let pixels: [UInt8]
    let width: Int
    let height: Int

    /// The same 768-px medium-quality gray rendering the legacy reader uses.
    init?(image: CGImage) {
        let scale = min(1, 768 / CGFloat(max(image.width, image.height)))
        let width = max(1, Int(CGFloat(image.width) * scale))
        let height = max(1, Int(CGFloat(image.height) * scale))
        var pixels = [UInt8](repeating: 255, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        self.init(pixels: pixels, width: width, height: height)
    }

    init(pixels: [UInt8], width: Int, height: Int) {
        self.pixels = pixels
        self.width = width
        self.height = height
    }

    /// The horizontally mirrored raster (left-to-right panel order).
    func mirrored() -> PipelineGrayRaster {
        guard width > 1, pixels.count == width * height else { return self }
        var flipped = pixels
        for row in 0..<height {
            let start = row * width
            for column in 0..<width { flipped[start + column] = pixels[start + width - 1 - column] }
        }
        return PipelineGrayRaster(pixels: flipped, width: width, height: height)
    }

    /// Pixel-free stand-in: layout frames painted dark on white, so frame
    /// gutters become the bright bands the panel splitter cuts at.
    init?(frames: [CGRect], pageSize: CGSize) {
        guard !frames.isEmpty, pageSize.width > 0, pageSize.height > 0 else { return nil }
        let scale = min(1, 768 / max(pageSize.width, pageSize.height))
        width = max(1, Int(pageSize.width * scale))
        height = max(1, Int(pageSize.height * scale))
        var pixels = [UInt8](repeating: 255, count: width * height)
        for frame in frames where !frame.isNull && [frame.minX, frame.minY, frame.maxX, frame.maxY].allSatisfy({
            $0.isFinite && abs($0) < 1e9
        }) {
            let x0 = max(0, Int((frame.minX * scale).rounded(.down))), x1 = min(width, Int((frame.maxX * scale).rounded(.up)))
            let y0 = max(0, Int((frame.minY * scale).rounded(.down))), y1 = min(height, Int((frame.maxY * scale).rounded(.up)))
            guard x0 < x1, y0 < y1 else { continue }
            for y in y0..<y1 { for x in x0..<x1 { pixels[y * width + x] = 0 } }
        }
        self.pixels = pixels
    }
}

enum PipelineGrouping {
    /// Groups lines into blocks (`id` == 0-based `readingOrder`); without `raster` the
    /// layout frames stand in for panel borders.
    static func group(
        _ lines: [PipelineLine],
        layout: [PipelineLayoutRegion],
        pageSize: CGSize,
        raster: PipelineGrayRaster? = nil,
        direction: PipelineReadingDirection = .rightToLeft
    ) -> [PipelineBlock] {
        let usable = lines.filter { line in
            line.polygon.count >= 3 && line.polygon.allSatisfy { $0.x.isFinite && $0.y.isFinite }
        }
        guard !usable.isEmpty else { return [] }
        let inputs = usable.map { line in
            PipelineParagraphGrouping.Input(polygon: line.polygon, bounds: line.bounds, vertical: line.vertical,
                confidence: Double(line.confidence), source: line.text)
        }
        let groups = PipelineParagraphGrouping.group(inputs, layout: layout)
            // Invalid geometry: keep every line as its own block.
            ?? usable.indices.map { index in
                PipelineParagraphGrouping.Group(members: [index], readingOrder: [index], polygon: usable[index].polygon,
                                          vertical: usable[index].vertical)
            }
        let balloons = layout.filter { $0.kind == .balloon && $0.bounds.isFinite && !$0.bounds.isEmpty }
        let blocks = groups.map { group -> PipelineBlock in
            let members = group.readingOrder.map { usable[$0] }
            let bounds = members.reduce(CGRect.null) { $0.union(polygonBounds($1.polygon)) }
            let measured = members.contains { $0.measure != nil }
                ? members.reduce(CGRect.null) { $0.union(polygonBounds($1.measure ?? $1.polygon)) } : nil
            let balloon = enclosingBalloon(bounds, balloons)
            // Ruby readings are erased with the block (S6 uses its lines) but are not part of its text or bounds.
            return PipelineBlock(id: 0, lines: members + group.readings.map { usable[$0] }, bounds: bounds, polygon: group.polygon,
                vertical: group.vertical, readingOrder: 0,
                sourceText: joinedText(members.map(\.text)), balloon: balloon, measureBounds: measured, detectedBalloon: balloon,
                readings: group.readingHints.isEmpty ? nil : group.readingHints)
        }
        return ordered(blocks, layout: layout, pageSize: pageSize, raster: raster, direction: direction)
    }

    /// S4 ruby pass (with the page frame): each rail is read again over its host's kanji run
    /// (`PipelineParagraphGrouping.rubyCrops`); a kana read at least as long as the rail's replaces the block's
    /// hint, its base taken from where the characters were emitted. Lines, text and geometry are unchanged.
    static func rereadRuby(_ blocks: [PipelineBlock], lines: [PipelineLine], frame: NativeOCRRGBAFrame,
                           engine: PipelineRecognitionEngine, rank: @escaping @Sendable () -> Int = { 0 }) async -> [PipelineBlock] {
        guard blocks.contains(where: { !($0.readings ?? []).isEmpty }) else { return blocks }
        let usable = lines.filter { line in
            line.polygon.count >= 3 && line.polygon.allSatisfy { $0.x.isFinite && $0.y.isFinite }
        }
        let inputs = usable.map { line in
            PipelineParagraphGrouping.Input(polygon: line.polygon, bounds: line.bounds, vertical: line.vertical,
                confidence: Double(line.confidence), source: line.text)
        }
        var blocks = blocks
        // Slots already reread, so a block glossing the same kanji twice (人=ひと, 人=ひと) fills each in turn.
        var taken: Set<[Int]> = []
        for (rail, host, crop) in PipelineParagraphGrouping.rubyCrops(inputs) {
            guard let old = PipelineParagraphGrouping.rubyHint(inputs[rail], host: inputs[host]),
                  let b = blocks.firstIndex(where: { $0.lines.contains { $0.polygon == usable[rail].polygon } }),
                  let slot = blocks[b].readings?.indices.first(where: { blocks[b].readings?[$0] == old && !taken.contains([b, $0]) })
            else { continue }
            taken.insert([b, slot])
            let polygon = [CGPoint(x: crop.minX, y: crop.minY), CGPoint(x: crop.maxX, y: crop.minY),
                           CGPoint(x: crop.maxX, y: crop.maxY), CGPoint(x: crop.minX, y: crop.maxY)]
            guard let result = try? await PipelineRecognition.readCharacters(polygon, frame: frame, engine: engine, rank: rank)
            else { continue }
            // Marks and strokes the crop catches past the ruby's ends are dropped; any left inside reject the read.
            var characters = result.characters.filter { !$0.text.allSatisfy(\.isWhitespace) }
            func kana(_ s: String) -> Bool { s.unicodeScalars.allSatisfy(PipelineReplyText.isKana) }
            while let first = characters.first, !kana(first.text) { characters.removeFirst() }
            while let last = characters.last, !kana(last.text) { characters.removeLast() }
            let text = characters.map(\.text).joined()
            let short = min(crop.width, crop.height)
            let pad = max(crop.width, crop.height) >= 1.5 * short ? short / PipelineTuning.current.recognitionLinePadDivisor : 0
            let along = crop.height + 2 * pad
            var hint: String?
            if let first = characters.first, let last = characters.last, characters.allSatisfy({ kana($0.text) }),
               result.read.confidence >= PipelineRecognition.minimumConfidence, text.count >= inputs[rail].source.count {
                // CTC emits near a character's middle: half a kana (the rail's width) past each emitted end.
                let start = crop.minY - pad + CGFloat(first.span.lowerBound) * along - crop.width / 2
                let end = crop.minY - pad + CGFloat(last.span.upperBound) * along + crop.width / 2
                let low = min(max(crop.minY, start), crop.maxY)
                hint = PipelineParagraphGrouping.rubyHint(inputs[rail], host: inputs[host], reading: text,
                                                          span: low...max(low, min(crop.maxY, end)))
            }
            if let hint { blocks[b].readings?[slot] = hint }
        }
        return blocks
    }

    /// `blocks` in reading order, renumbered (`id` == `readingOrder` == rank).
    static func ordered(_ blocks: [PipelineBlock], layout: [PipelineLayoutRegion], pageSize: CGSize,
                        raster: PipelineGrayRaster?, direction: PipelineReadingDirection) -> [PipelineBlock] {
        readingOrder(blocks, layout: layout, pageSize: pageSize, raster: raster, direction: direction).enumerated().map { rank, index in
            var block = blocks[index]
            block.id = rank
            block.readingOrder = rank
            return block
        }
    }

    /// Top-to-bottom bands of overlapping rows, ordered inside by the reading direction
    /// (left-to-right for strips); paged directions then apply panel ranks from gutters.
    static func readingOrder(_ blocks: [PipelineBlock], layout: [PipelineLayoutRegion], pageSize: CGSize,
                             raster: PipelineGrayRaster?, direction: PipelineReadingDirection = .rightToLeft) -> [Int] {
        guard blocks.count > 1 else { return Array(blocks.indices) }
        let byTop = blocks.indices.sorted { blocks[$0].bounds.minY < blocks[$1].bounds.minY }
        var bands: [[Int]] = []
        var bottom = -CGFloat.infinity
        for index in byTop {
            let box = blocks[index].bounds
            // A new band starts strictly below every block of the current one.
            if bands.isEmpty || box.minY > bottom {
                bands.append([index])
                bottom = box.maxY
            } else {
                bands[bands.count - 1].append(index)
                bottom = max(bottom, box.maxY)
            }
        }
        let rightToLeft = direction == .rightToLeft
        let base = bands.flatMap { band in
            band.sorted { first, second in
                let a = blocks[first].bounds, b = blocks[second].bounds
                if rightToLeft { return a.maxX == b.maxX ? first < second : a.maxX > b.maxX }
                return a.minX == b.minX ? first < second : a.minX < b.minX
            }
        }
        guard direction != .topToBottom else { return base }
        let frames = layout.filter { $0.kind == .frame && $0.score >= PipelineTuning.current.layoutFrameFloor }.map(\.bounds)
        guard let source = raster ?? PipelineGrayRaster(frames: frames, pageSize: pageSize),
              pageSize.width > 0, pageSize.height > 0 else { return base }
        // Left-to-right panels are right-to-left panels of the mirrored page.
        let gray = rightToLeft ? source : source.mirrored()
        let page = CGRect(origin: .zero, size: pageSize)
        let inputs = base.map { index -> ReaderTranslationPanelOrder.Input in
            let box = blocks[index].bounds.intersection(page)
            let rect = box.isNull ? CGRect(x: 0, y: 0, width: 1 / pageSize.width, height: 1 / pageSize.height) : box
            var normalized = CGRect(x: rect.minX / pageSize.width, y: rect.minY / pageSize.height,
                                    width: max(rect.width, 1) / pageSize.width, height: max(rect.height, 1) / pageSize.height)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            if !rightToLeft { normalized.origin.x = 1 - normalized.maxX }
            return .init(rect: normalized, isVertical: blocks[index].vertical)
        }
        let ranks = ReaderTranslationPanelOrder.rightToLeftRanks(pixels: gray.pixels, width: gray.width,
                                                                 height: gray.height, inputs: inputs)
        guard ranks.sorted() == Array(base.indices) else { return base }
        var ordered = Array(repeating: 0, count: base.count)
        for (slot, rank) in ranks.enumerated() { ordered[rank] = base[slot] }
        return ordered
    }

    /// The smallest balloon holding at least half of the block.
    static func enclosingBalloon(_ bounds: CGRect, _ balloons: [PipelineLayoutRegion]) -> CGRect? {
        guard !bounds.isNull, bounds.width > 0, bounds.height > 0 else { return nil }
        let area = bounds.width * bounds.height
        return balloons.filter { $0.score >= PipelineLayoutRegion.balloonFloor }.map(\.bounds).filter { balloon in
            let overlap = balloon.intersection(bounds)
            return !overlap.isNull && overlap.width * overlap.height >= area / 2
        }.min { $0.width * $0.height < $1.width * $1.height }
    }

    /// CJK runs join directly; anything else joins with one space.
    static func joinedText(_ parts: [String]) -> String {
        parts.reduce(into: "") { result, part in
            guard !part.isEmpty else { return }
            if let last = result.unicodeScalars.last, let first = part.unicodeScalars.first,
               !(isCJK(last) && isCJK(first)) {
                result += " "
            }
            result += part
        }
    }

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2E80...0xA4CF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x323AF, 0x2000...0x206F: true
        default: false
        }
    }

    static func polygonBounds(_ points: [CGPoint]) -> CGRect {
        points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
    }
}

private extension CGRect {
    var isFinite: Bool {
        !isNull && [minX, minY, maxX, maxY].allSatisfy(\.isFinite)
    }
}

/// S4 column merge: vertical blocks set side by side in one balloon as columns of one paragraph become one block.
/// A pair qualifies when both are vertical non-background text with tops within 0.1 em, heights within 1.5x, line
/// widths within 1.25x and 0 < gap <= 2.5 em; the paper around the first reaches the second (4-connected flood on
/// the S4 gray raster within +-14 em, both blocks' lines erased, holes filled) and the flood with the ink closed by 6
/// cells stays enclosed; and the columns are tight (gap <= 1.05 em) or widely pitched inside the blocks (median line
/// pitch >= 1.38 em). Em = the smaller block median line width. Fit on the GT merges of pages 0063/0064/0807/0135,
/// excluding every other same-balloon pair of the 830 pages.
extension PipelineGrouping {
    static let columnTop: CGFloat = 0.1, columnHeight: CGFloat = 1.5, columnWidth: CGFloat = 1.25, columnGap: CGFloat = 2.5
    static let columnTightGap: CGFloat = 1.05, columnWidePitch: CGFloat = 1.38, columnClose = 6
    /// Stacked pieces of one column: share of the narrower width they overlap in x, and the most gap (em) between them.
    static let columnStack: CGFloat = 0.8, columnStackGap: CGFloat = 0.5

    static func mergeColumns(_ blocks: [PipelineBlock], raster: PipelineGrayRaster?, pageSize: CGSize,
                             layout: [PipelineLayoutRegion], direction: PipelineReadingDirection) -> [PipelineBlock] {
        guard let raster, raster.width > 2, raster.height > 2, raster.pixels.count == raster.width * raster.height,
              pageSize.width >= 1, pageSize.height >= 1, blocks.count > 1 else { return blocks }
        let grid = PipelineLearnedInterior.Grid(raster: raster, sx: CGFloat(raster.width) / pageSize.width,
                                                sy: CGFloat(raster.height) / pageSize.height)
        let median = PipelineCohort.median
        let candidates = blocks.indices.filter { blocks[$0].vertical && blocks[$0].role != .background && !blocks[$0].lines.isEmpty }
        let em = Dictionary(uniqueKeysWithValues: candidates.map { ($0, median(blocks[$0].lines.map(\.bounds.width))) })
        var parent = Array(blocks.indices)
        func root(_ i: Int) -> Int { parent[i] == i ? i : root(parent[i]) }
        var merged = false
        for (n, i) in candidates.enumerated() {
            for j in candidates[(n + 1)...] {
                let a = blocks[i].bounds, b = blocks[j].bounds
                let ea = em[i]!, eb = em[j]!, e = min(ea, eb)
                guard e > 0, a.height > 0, b.height > 0 else { continue }
                let gap = max(a.minX, b.minX) - min(a.maxX, b.maxX)
                // One column broken in two, one piece under the other (page 0193): same x span and line width,
                // touching or overlapping.
                let across = min(a.maxX, b.maxX) - max(a.minX, b.minX)
                if across >= columnStack * min(a.width, b.width), max(a.minY, b.minY) - min(a.maxY, b.maxY) <= columnStackGap * e,
                   let wa = blocks[i].lines.map(\.bounds.width).max(), let wb = blocks[j].lines.map(\.bounds.width).max(),
                   max(wa, wb) / max(1, min(wa, wb)) <= columnWidth {
                    parent[root(j)] = root(i)
                    merged = true
                    continue
                }
                guard abs(a.minY - b.minY) <= columnTop * e, max(a.height, b.height) / min(a.height, b.height) <= columnHeight,
                      gap > 0, gap <= columnGap * e, max(ea, eb) / e <= columnWidth else { continue }
                var pitches: [CGFloat] = []
                for block in [blocks[i], blocks[j]] {
                    let xs = block.lines.map(\.bounds.minX).sorted()
                    pitches += zip(xs, xs.dropFirst()).map { $1 - $0 }
                }
                let pitch = pitches.isEmpty ? 0 : median(pitches)
                guard gap <= columnTightGap * e || pitch >= columnWidePitch * e,
                      sharePaper(blocks[i], blocks[j], em: e, grid: grid) else { continue }
                parent[root(j)] = root(i)
                merged = true
            }
        }
        guard merged else { return blocks }
        var groups: [Int: [Int]] = [:]
        for i in blocks.indices { groups[root(i), default: []].append(i) }
        let balloons = layout.filter { $0.kind == .balloon && $0.bounds.isFinite && !$0.bounds.isEmpty }
        var out: [PipelineBlock] = []
        for i in blocks.indices where root(i) == i {
            let members = groups[i]!.sorted { blocks[$0].readingOrder < blocks[$1].readingOrder }
            guard members.count > 1 else { out.append(blocks[i]); continue }
            var block = blocks[members[0]]
            let parts = members.map { blocks[$0] }
            block.lines = parts.flatMap(\.lines)
            block.bounds = parts.reduce(CGRect.null) { $0.union($1.bounds) }
            let r = block.bounds
            block.polygon = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                             CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
            block.sourceText = joinedText(parts.map(\.sourceText))
            let readings = parts.flatMap { $0.readings ?? [] }
            block.readings = readings.isEmpty ? nil : readings
            block.measureBounds = parts.contains { $0.measureBounds != nil }
                ? parts.reduce(CGRect.null) { $0.union($1.measureBounds ?? $1.bounds) } : nil
            block.balloon = enclosingBalloon(block.bounds, balloons)
            block.detectedBalloon = block.balloon
            out.append(block)
        }
        return ordered(out, layout: layout, pageSize: pageSize, raster: raster, direction: direction)
    }

    /// The paper flood from `a` (both blocks' lines erased) covers more than half of `b`'s cells, and the flood with
    /// the ink closed by `columnClose` cells does not touch the window edge.
    static func sharePaper(_ a: PipelineBlock, _ b: PipelineBlock, em: CGFloat, grid: PipelineLearnedInterior.Grid) -> Bool {
        guard let sa = grid.cells(a.bounds), let sb = grid.cells(b.bounds) else { return false }
        let e = max(1, Int((em * grid.sx).rounded(.up)))
        let x0 = max(0, min(sa.x0, sb.x0) - 14 * e), y0 = max(0, min(sa.y0, sb.y0) - 14 * e)
        let x1 = min(grid.width, max(sa.x1, sb.x1) + 14 * e), y1 = min(grid.height, max(sa.y1, sb.y1) + 14 * e)
        let w = x1 - x0, h = y1 - y0
        guard w > 0, h > 0 else { return false }
        let paper = PipelineLearnedInterior.paper(grid, sa).0
        var dirty = [Bool](repeating: false, count: w * h)
        for y in 0..<h { for x in 0..<w { dirty[y * w + x] = abs(grid.gray(x + x0, y + y0) - paper) > 64 } }
        let pad = max(2, Int((em * grid.sx * 0.2).rounded()))
        for line in a.lines + b.lines {
            guard let c = grid.cells(line.bounds) else { continue }
            let ly0 = max(0, c.y0 - pad - y0), ly1 = min(h, max(0, c.y1 + pad - y0))
            let lx0 = max(0, c.x0 - pad - x0), lx1 = min(w, max(0, c.x1 + pad - x0))
            guard ly0 < ly1, lx0 < lx1 else { continue }
            for y in ly0..<ly1 { for x in lx0..<lx1 { dirty[y * w + x] = false } }
        }
        let seed = (sa.x0 - x0, sa.y0 - y0, sa.x1 - x0, sa.y1 - y0)
        func flood(_ blocked: [Bool]) -> [Bool]? {
            var on = [Bool](repeating: false, count: w * h), stack: [Int] = []
            for y in seed.1..<seed.3 { for x in seed.0..<seed.2 where !blocked[y * w + x] && !on[y * w + x] {
                on[y * w + x] = true; stack.append(y * w + x)
            } }
            guard !stack.isEmpty else { return nil }
            spread(&on, &stack) { !blocked[$0] }
            // Holes: cells not reached from the edge through cells outside the flood.
            var outside = [Bool](repeating: false, count: w * h), edge: [Int] = []
            for k in 0..<(w * h) where !on[k] {
                let x = k % w, y = k / w
                if x == 0 || y == 0 || x == w - 1 || y == h - 1 { outside[k] = true; edge.append(k) }
            }
            spread(&outside, &edge) { !on[$0] }
            return (0..<(w * h)).map { on[$0] || !outside[$0] }
        }
        func spread(_ on: inout [Bool], _ stack: inout [Int], _ open: (Int) -> Bool) {
            while let k = stack.popLast() {
                let x = k % w, y = k / w
                for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] where nx >= 0 && ny >= 0 && nx < w && ny < h {
                    let n = ny * w + nx
                    if !on[n] && open(n) { on[n] = true; stack.append(n) }
                }
            }
        }
        guard let open = flood(dirty) else { return false }
        var inside = 0, total = 0
        for y in (sb.y0 - y0)..<(sb.y1 - y0) { for x in (sb.x0 - x0)..<(sb.x1 - x0) { total += 1; if open[y * w + x] { inside += 1 } } }
        guard total > 0, Double(inside) / Double(total) > 0.5 else { return false }
        var closed = dirty
        for _ in 0..<columnClose {
            let prev = closed
            for k in 0..<(w * h) where !prev[k] {
                let x = k % w, y = k / w
                if (x > 0 && prev[k - 1]) || (x < w - 1 && prev[k + 1]) || (y > 0 && prev[k - w]) || (y < h - 1 && prev[k + w]) { closed[k] = true }
            }
        }
        guard let shut = flood(closed) else { return false }
        for x in 0..<w where shut[x] || shut[(h - 1) * w + x] { return false }
        for y in 0..<h where shut[y * w] || shut[y * w + w - 1] { return false }
        return true
    }
}
