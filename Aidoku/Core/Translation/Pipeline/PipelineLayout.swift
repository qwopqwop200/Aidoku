import CoreGraphics
import CoreText
import Foundation

// S9: per block, the largest size whose wrapped text fits the balloon interior (else the block bounds
// plus a margin); below the floor the box grows, then the text may overflow it (clamped to the page).
// Its `layout*` knobs live in PipelineTuning (fitted on tools/typeset_score.py).
enum PipelineLayout {
    /// Smallest size the fit search may choose before the box is allowed to grow.
    static let floorPixels: CGFloat = 10
    /// A one-line source that has to wrap grows no larger than this x its source size (the balloon cap is
    /// for text that keeps its shape; a title broken into lines at 1.35x reads as a different line).
    static let oneLineWrapCap: CGFloat = 1.05
    /// Shortest word (graphemes) a family re-fit may split between syllables to keep the family's size.
    static let splitWordLength = 5
    /// Text outside a balloon may re-wrap this many source em past its lettering box on each side (`widen`),
    /// into a frame at most `outsideGrowth` x as wide as the one it had.
    static let outsideReach: CGFloat = 1
    static let outsideGrowth: CGFloat = 1.5
    /// Least space between two painted frames side by side, in em of the painted size (page 0011: two
    /// columns 2 px, then 25 px apart at 66 px, read as touching).
    static let sideGap: CGFloat = 1
    /// Text set one word a line may widen its box this many source em a side (page 0073).
    static let oneWordReach: CGFloat = 1.5
    /// Widest a frame re-wraps to in `fillBalloons` and `spreadRows`, in em of its painted size (lines of about
    /// seven letters: two-letter lines read badly, and a wider frame drifts far from its source).
    static let rowLineCap: CGFloat = 7
    /// Inside a detected balloon's inscribed ellipse, text keeps this many em clear (`fillBalloons`, `spreadRows`).
    static let balloonMargin: CGFloat = 0.3
    /// Balloon outline as a superellipse |x/a|^n + |y/b|^n = 1: rounder than a rectangle, fuller than an ellipse.
    static let balloonRoundness: CGFloat = 4
    /// How far past a detected balloon's outline a `widen` re-wrap may reach, in em.
    static let balloonOverflow: CGFloat = 0.25
    /// Fit-search cap relative to the source lettering size (`layoutBalloonCap`, 1.35x, in a balloon).
    static func capRatio(_ block: PipelineBlock) -> CGFloat { block.balloon != nil ? PipelineTuning.current.layoutBalloonCap : 1 }
    /// Margin added around block bounds, relative to source px (clamped 4...24 px).
    static let marginRatio: CGFloat = 0.2
    /// Line advance in em; matches the legacy renderer's Korean line height (1.18 em).
    static let lineHeightEm: CGFloat = 1.18
    /// Painted ink of one line in em (0.83 above, 0.11 below the baseline).
    static let inkHeightEm: CGFloat = 0.94
    /// Baseline below the top of a line's ink, in em.
    static let inkAscentEm: CGFloat = 0.83
    /// Vertical cell advance per character, in em.
    static let verticalAdvanceEm: CGFloat = 1.02
    /// Fraction of the box width used for wrapping, leaving room for kerning drift.
    static let widthSlack: CGFloat = 0.97
    /// Smallest whole-word size, relative to the split-word size, that is preferred over splitting.
    static var wholeWordRatio: CGFloat { PipelineTuning.current.layoutWholeWordRatio }
    /// Tilted text keeps the source tilt down to this share of its upright size.
    static let rotationSizeRatio: CGFloat = 0.9
    /// The strict Korean line-break rules yield when the fit they allow is below this share of the relaxed one.
    static let strictRuleRatio: CGFloat = 0.9
    /// A stacked horizontal fit yields to vertical columns at no less than this share of its size.
    static let stackedVerticalRatio: CGFloat = 0.85
    /// Widest spill past a detected balloon's side, as a share of its width.
    static let spillShare: CGFloat = 0.25
    /// A horizontal wrap with a line of fewer than two letters among two or more lines.
    static func loneLetter(_ item: PipelinePlacedText) -> Bool {
        !item.vertical && item.lines.count >= 2 && item.lines.contains { $0.filter { $0 != " " }.count < 2 }
    }
    /// How far sideways (source em a side) a narrow column widens to try horizontal lines before going vertical.
    static let horizontalReach: CGFloat = 4
    /// Vertical source columns at most this many source em apart share their room when one is squeezed (`place`).
    static let clusterGap: CGFloat = 1.5
    /// A single vertical narration column at least this many times taller than wide stays a column (`placeBlockOnce`).
    static let columnAspect: CGFloat = 8
    /// A vertical source tilted less than this (radians, 4 degrees) is set upright.
    static let uprightLean: CGFloat = 4 * .pi / 180
    /// A panel narrower than this many source em does not bound a flattened column (`placeBlockOnce`).
    static let narrowPanel: CGFloat = 3
    /// Compaction may take a wrap up to this much wider than the narrowest one when it has fewer bad breaks.
    static let compactBreakWidth: CGFloat = 1.15

    /// Three or more horizontal lines averaging under two graphemes (a vertical stack).
    static func isStacked(_ fit: Fit) -> Bool {
        guard !fit.vertical, fit.lines.count >= 3 else { return false }
        let graphemes = fit.lines.reduce(0) { $0 + $1.filter { $0 != " " }.count }
        return graphemes < fit.lines.count * 2
    }

    // MARK: - Contract

    static func place(_ blocks: [PipelineBlock], pageSize: CGSize) -> [PipelinePlacedText] {
        let page = CGRect(origin: .zero, size: pageSize)
        guard page.width >= 1, page.height >= 1 else { return [] }
        let tuning = PipelineTuning.current
        var paintable = blocks.filter(isPaintable).sorted {
            ($0.readingOrder, $0.id) < ($1.readingOrder, $1.id)
        }
        // A page of narration only (a prose page) keeps its single vertical columns; with any dialogue or sound effect
        // on the page every column is set horizontally (pages 0002, 0083).
        if paintable.allSatisfy({ $0.role == .narration }) {
            for index in paintable.indices { paintable[index].keepsColumn = true }
        }
        let sourceBounds = paintable.map { $0.bounds.intersection(page) }
        let plan = PipelineCohort.plan(paintable, sources: paintable.map(sourcePixels), capRatio: capRatio, floor: floorPixels)
        // Shaped once per block; family re-fits reuse it.
        let texts = paintable.map(measured)
        func obstacles(_ index: Int, _ frames: [CGRect]) -> [CGRect] {
            frames + sourceBounds.enumerated().compactMap { other, rect in other != index && !rect.isNull ? rect : nil }
        }
        // Other blocks' balloons: a spilling balloon block stops at them.
        func balloons(_ index: Int) -> [CGRect] {
            paintable.enumerated().compactMap { other, block in
                other != index && block.detectedBalloon != paintable[index].detectedBalloon ? block.detectedBalloon : nil
            }
        }
        var placed: [PipelinePlacedText] = []
        var frames: [CGRect] = []
        for (index, block) in paintable.enumerated() {
            let result = placeBlock(block, text: texts[index], page: page, obstacles: obstacles(index, frames), placedFrames: frames,
                                    source: plan.sources[index], cap: plan.caps[index])
            placed.append(result)
            frames.append(result.bounds)
        }
        // Families: members are re-fitted at the family size (earlier frames, else all), kept when no larger and clear.
        let firstFits = placed.map(\.fontPixels)
        var sizes = plan.cohorts.map {
            PipelineCohort.familySize(cap: plan.caps[$0[0]], fits: $0.map { placed[$0].fontPixels },
                                      vertical: $0.map { paintable[$0].vertical }, share: tuning.layoutFamilyShare)
        }
        let firstSizes = sizes
        // One page scale (off by default): every family takes the smallest family step.
        if tuning.layoutPageScale >= 0.5,
           let scale = zip(plan.cohorts, sizes).compactMap({ group, size in size.map { $0 / plan.caps[group[0]] } }).min() {
            sizes = zip(plan.cohorts, sizes).map { group, size in
                size.map { _ in max(min(plan.caps[group[0]], PipelineCohort.minimumPixels), (plan.caps[group[0]] * scale * 4).rounded(.down) / 4) }
            }
        }
        // Words of `splitWordLength` graphemes or more may split when that keeps a family's size.
        func splits(_ index: Int) -> Bool {
            texts[index].paragraphs.joined().contains { $0.characters.count >= splitWordLength }
        }
        for (number, (cohort, family)) in zip(plan.cohorts, sizes).enumerated() {
            guard var size = family else { continue }
            // A member held below the family size by a word too long for its balloon splits that word (between
            // syllables) rather than pull the whole family down to it (page 0028: one 7-syllable word).
            for index in cohort where placed[index].fontPixels < size - 0.01 && splits(index) && texts[index].widestWord * size / referenceSize
                > placed[index].frame.width {
                let others = frames.enumerated().compactMap { $0.offset != index ? $0.element : nil }
                for context in [Array(frames[..<index]), others] {
                    let result = placeBlock(paintable[index], text: texts[index], page: page, obstacles: obstacles(index, context),
                                            placedFrames: context, source: plan.sources[index], cap: plan.caps[index], limit: size,
                                            splitWords: true)
                    if result.fontPixels > placed[index].fontPixels + 0.01, !intersectsAny(result.bounds, others) {
                        placed[index] = result
                        frames[index] = result.bounds
                        break
                    }
                }
            }
            // A re-fit can land below the family size; the family then follows its smallest member (3 more rounds).
            for round in 0..<4 {
                if round > 0 {
                    // Members a family share below 1 spared (first fit under the family's own step) are not followed,
                    // nor members squeezed under the lowest step of a 1.05x cap (fixed to the source size, so a
                    // larger balloon cap does not leave more members behind).
                    let own = tuning.layoutFamilyShare < 1 ? firstSizes[number] ?? 0 : 0
                    let reached = cohort.filter {
                        firstFits[$0] >= max(own, ((min(plan.caps[$0], plan.sources[$0] * oneLineWrapCap) * PipelineCohort.steps.last!) * 4)
                            .rounded(.down) / 4) - 0.01
                    }
                    guard let low = PipelineCohort.lowestFit(reached.map { placed[$0].fontPixels }, vertical: reached.map { paintable[$0].vertical },
                                                             firstFits: reached.map { firstFits[$0] }),
                          low < size - 0.01 else { break }
                    size = (low * 4).rounded(.down) / 4
                }
                for index in cohort where placed[index].fontPixels > size + 0.01 {
                    let others = frames.enumerated().compactMap { $0.offset != index ? $0.element : nil }
                    for context in [Array(frames[..<index]), others] {
                        var result = placeBlock(paintable[index], text: texts[index], page: page, obstacles: obstacles(index, context),
                                                placedFrames: context, source: plan.sources[index], cap: plan.caps[index], limit: size)
                        if result.fontPixels < size - 0.01, splits(index) {
                            let split = placeBlock(paintable[index], text: texts[index], page: page, obstacles: obstacles(index, context),
                                                   placedFrames: context, source: plan.sources[index], cap: plan.caps[index], limit: size,
                                                   splitWords: true)
                            if split.fontPixels > result.fontPixels + 0.01 { result = split }
                        }
                        if result.fontPixels <= placed[index].fontPixels, !intersectsAny(result.bounds, others) {
                            placed[index] = result
                            frames[index] = result.bounds
                            break
                        }
                    }
                }
            }
            // Side-by-side vertical columns set in horizontal lines, one squeezed below the family size between the others,
            // share the room their balloons span: side by side as the columns stood, tops level, each as narrow as its
            // lines allow (two letters or more a line) at the largest size up to the family size (page 0114: the middle of
            // three columns was cut to 33 px and pulled its family down with it).
            if let squeezed = cohort.filter({ paintable[$0].vertical && !placed[$0].vertical && placed[$0].fontPixels < size - 0.01 })
                .min(by: { placed[$0].fontPixels < placed[$1].fontPixels }) {
                let flat = cohort.filter { paintable[$0].vertical && !placed[$0].vertical && placed[$0].angle == nil }
                func beside(_ a: Int, _ b: Int) -> Bool {
                    let x = sourceBounds[a], y = sourceBounds[b]
                    let overlap = min(x.maxY, y.maxY) - max(x.minY, y.minY)
                    let gap = max(x.minX, y.minX) - min(x.maxX, y.maxX)
                    return overlap >= 0.5 * min(x.height, y.height) && gap <= clusterGap * max(plan.sources[a], plan.sources[b])
                }
                var group = [squeezed]
                var grew = true
                while grew {
                    grew = false
                    for other in flat where !group.contains(other) && group.contains(where: { beside($0, other) }) {
                        group.append(other)
                        grew = true
                    }
                }
                if group.count >= 2 {
                    group.sort { sourceBounds[$0].minX < sourceBounds[$1].minX }
                    let room = group.map { targetBox(paintable[$0], page: page, source: plan.sources[$0], obstacles: []) }
                        .reduce(CGRect.null) { $0.union($1) }.intersection(page)
                    let outside = frames.enumerated().compactMap { group.contains($0.offset) ? nil : $0.element }
                    let span = group.map { sourceBounds[$0] }.reduce(CGRect.null) { $0.union($1) }
                    // Narrowest frame for one member whose lines fit `height` (nil when none does).
                    func narrowest(_ index: Int, _ s: CGFloat, _ height: CGFloat) -> (CGRect, Fit)? {
                        let inset = strokeWidth(for: paintable[index], fontPixels: s)
                        var width = 2 * s
                        while width <= room.width - 2 * inset + 0.01 {
                            let fit = horizontalFit(texts[index], size: s, width: width)
                            if fit.extent.height + 2 * inset <= height + 0.01, fit.extent.width <= width + 0.01,
                               fit.lines.count == 1 || fit.lines.allSatisfy({ $0.filter { $0 != " " }.count >= 2 }) {
                                return (CGRect(x: 0, y: 0, width: fit.extent.width + 2 * inset, height: fit.extent.height + 2 * inset), fit)
                            }
                            width += 0.25 * s
                        }
                        return nil
                    }
                    func cluster(_ s: CGFloat) -> [PipelinePlacedText]? {
                        let gap = sideGap * s
                        var height = 1.5 * s
                        while height <= room.height + 0.01 {
                            let items = group.compactMap { narrowest($0, s, height) }
                            if items.count == group.count {
                                let total = items.reduce(0) { $0 + $1.0.width } + gap * CGFloat(items.count - 1)
                                if total <= room.width + 0.01 {
                                    var x = min(max(span.midX - total / 2, room.minX), room.maxX - total)
                                    let top = min(max(span.minY, room.minY), room.maxY - items.map(\.0.height).max()!)
                                    var result: [PipelinePlacedText] = []
                                    for (index, item) in zip(group, items) {
                                        let frame = CGRect(x: x, y: top, width: item.0.width, height: item.0.height)
                                        guard page.contains(frame.insetBy(dx: 0.5, dy: 0.5)), !intersectsAny(frame, outside) else { return nil }
                                        result.append(PipelinePlacedText(blockID: paintable[index].id, frame: frame, fontPixels: s,
                                                                         vertical: false, lines: item.1.lines))
                                        x += item.0.width + gap
                                    }
                                    return result
                                }
                            }
                            height += 0.5 * s
                        }
                        return nil
                    }
                    if let best = NativeTranslationFontFitSearch.largestFitting(minimum: placed[squeezed].fontPixels + 0.25, maximum: size,
                                                                                 fits: { cluster($0) != nil }),
                       let found = cluster(best) {
                        for (index, item) in zip(group, found) {
                            placed[index] = item
                            frames[index] = item.bounds
                        }
                    }
                }
            }
            // A vertical source set in horizontal lines below the family size takes the family down with it, so the
            // family keeps one size (page 0114: one hemmed-in column at 33 px among 61.75 px text).
            if let low = cohort.filter({ paintable[$0].vertical && !placed[$0].vertical }).map({ placed[$0].fontPixels }).min(),
               low < size - 0.01 {
                for index in cohort where placed[index].fontPixels > low + 0.01 {
                    let others = frames.enumerated().compactMap { $0.offset != index ? $0.element : nil }
                    for context in [Array(frames[..<index]), others] {
                        let result = placeBlock(paintable[index], text: texts[index], page: page, obstacles: obstacles(index, context),
                                                placedFrames: context, source: plan.sources[index], cap: plan.caps[index], limit: low)
                        if result.fontPixels <= placed[index].fontPixels, !intersectsAny(result.bounds, others) {
                            placed[index] = result
                            frames[index] = result.bounds
                            break
                        }
                    }
                }
            }
        }
        if tuning.layoutGrow {
            grow(&placed, paintable, texts: texts, plan: plan, page: page, obstacles: { obstacles($0, []) })
        }
        if tuning.layoutBalloonSpill > 0 {
            spill(&placed, paintable, texts: texts, plan: plan, page: page, obstacles: { obstacles($0, []) },
                  balloons: balloons)
        }
        alignStarts(&placed, paintable, sources: plan.sources, page: page, cohorts: plan.cohorts)
        alignStacks(&placed, paintable, sources: plan.sources, page: page, cohorts: plan.cohorts)
        if tuning.layoutBalloonWide {
            widen(&placed, paintable, texts: texts, page: page, sources: plan.sources)
        }
        fillBalloons(&placed, paintable, texts: texts, page: page)
        if tuning.layoutBalloonCentre {
            centreInBalloons(&placed, paintable, page: page)
        }
        spreadRows(&placed, paintable, texts: texts, page: page, sources: plan.sources)
        if tuning.layoutBalloonCentre {
            centreInBalloons(&placed, paintable, page: page)
        }
        spaceApart(&placed, paintable, sources: plan.sources, page: page)
        // Last: a shared line can set two frames side by side in the wrong order (reading order wins).
        keepReadingOrder(&placed, paintable, page: page)
        // One alignment per cohort: the majority of its horizontal members (narration left, else centre).
        for cohort in plan.cohorts {
            let members = cohort.filter { !placed[$0].vertical }
            guard members.count > 1 else { continue }
            let left = members.filter { paintable[$0].role == .narration }.count
            let selected = left > members.count - left
            for index in members where (paintable[index].role == .narration) != selected { placed[index].leading = selected }
        }
        if tuning.layoutConfine {
            confine(&placed, paintable, texts: texts, page: page)
        }
        keepOffEdge(&placed, paintable, page: page)
        return placed
    }

    /// Painted text keeps `edgeGap` em of its painted size clear of the page edge (page 0010: a free line
    /// widened onto the right edge); a side whose source lettering sat nearer keeps the source's gap.
    static let edgeGap: CGFloat = 0.5
    /// The page less `edgeGap` em per side, or less the source's own gap where that is smaller.
    static func inner(_ page: CGRect, source: CGRect, em: CGFloat) -> CGRect {
        let m = edgeGap * em
        let left = page.minX + min(m, max(0, source.minX - page.minX)), right = page.maxX - min(m, max(0, page.maxX - source.maxX))
        let top = page.minY + min(m, max(0, source.minY - page.minY)), bottom = page.maxY - min(m, max(0, page.maxY - source.maxY))
        return CGRect(x: left, y: top, width: max(0, right - left), height: max(0, bottom - top))
    }
    static func keepOffEdge(_ placed: inout [PipelinePlacedText], _ blocks: [PipelineBlock], page: CGRect) {
        func area(_ a: CGRect, _ b: CGRect) -> CGFloat { let i = a.intersection(b); return i.isNull ? 0 : i.width * i.height }
        for index in placed.indices where placed[index].angle == nil && blocks[index].detectedBalloon == nil {
            let frame = placed[index].frame, em = placed[index].fontPixels
            let room = inner(page, source: blocks[index].bounds, em: placed[index].fontPixels)
            let left = room.minX, right = room.maxX, top = room.minY, bottom = room.maxY
            func shift(_ low: CGFloat, _ high: CGFloat, _ from: CGFloat, _ to: CGFloat) -> CGFloat {
                guard to - from <= high - low else { return 0 }
                return from < low ? low - from : to > high ? high - to : 0
            }
            let dx = shift(left, right, frame.minX, frame.maxX), dy = shift(top, bottom, frame.minY, frame.maxY)
            guard dx != 0 || dy != 0 else { continue }
            // Other frames count with half an em around them, so the move does not set two frames touching.
            let others = placed.indices.filter { $0 != index }.map { placed[$0].bounds.insetBy(dx: -em / 2, dy: -em / 4) }
            let foreign = blocks.indices.filter { $0 != index }.compactMap { blocks[$0].detectedBalloon }
                .filter { $0 != blocks[index].detectedBalloon }
            func cost(_ rect: CGRect) -> (CGFloat, CGFloat, CGFloat) {
                (others.map { area(rect, $0) }.reduce(0, +), foreign.map { area(rect, $0) }.reduce(0, +),
                 blocks[index].detectedBalloon.map { rect.width * rect.height - area(rect, $0) } ?? 0)
            }
            let now = cost(frame)
            // The whole way, else part of it, without landing more on other frames, balloons or out of its own.
            for share in [1, 0.75, 0.5, 0.25] as [CGFloat] {
                let moved = frame.offsetBy(dx: dx * share, dy: dy * share), after = cost(moved)
                if after.0 <= now.0 + 0.5, after.1 <= now.1 + 0.5, after.2 <= now.2 + 0.5 {
                    placed[index].frame = moved
                    break
                }
            }
        }
    }

    /// Pairs that share a start line once `alignStarts`/`alignStacks` run (top within 0.1 em, or edge for stacks).
    static func alignedPairs(_ frames: [PipelinePlacedText], _ blocks: [PipelineBlock], plan: PipelineCohort.Plan,
                             page: CGRect) -> Int {
        var copy = frames
        alignStarts(&copy, blocks, sources: plan.sources, page: page, cohorts: plan.cohorts)
        alignStacks(&copy, blocks, sources: plan.sources, page: page, cohorts: plan.cohorts)
        var count = 0
        for a in copy.indices {
            for b in copy.indices where b > a && blocks[a].vertical == blocks[b].vertical && blocks[a].panel == blocks[b].panel {
                let em = min(plan.sources[a], plan.sources[b])
                if abs(blocks[a].bounds.minY - blocks[b].bounds.minY) <= 0.75 * em,
                   abs(copy[a].frame.minY - copy[b].frame.minY) < 0.1 * em { count += 1 }
                if let edge = stackEdge(blocks[a].bounds, blocks[b].bounds, em: em) {
                    let one = copy[a].frame, two = copy[b].frame
                    let gap = edge == .left ? abs(one.minX - two.minX) : edge == .right ? abs(one.maxX - two.maxX) : abs(one.midX - two.midX)
                    if gap < 0.1 * em { count += 1 }
                }
            }
        }
        return count
    }

    /// Larger sizes made room for by pushing neighbours: each family (a block outside families alone) tries
    /// the cohort steps above its size, largest first. Every member is fitted at that step in its own box
    /// as if no other translation were placed; the members and the frames they land on are then pushed
    /// apart (`separate`, across then along) inside their own balloons. The first step where every member
    /// reaches the size and no two frames overlap is kept.
    static func grow(_ placed: inout [PipelinePlacedText], _ blocks: [PipelineBlock], texts: [MeasuredText],
                     plan: PipelineCohort.Plan, page: CGRect, obstacles: (Int) -> [CGRect]) {
        let inFamily = Set(plan.cohorts.joined())
        let groups = plan.cohorts + blocks.indices.filter { !inFamily.contains($0) }.map { [$0] }
        func clear(_ frames: [PipelinePlacedText]) -> Bool {
            for a in frames.indices { for b in frames.indices where b > a && frames[a].bounds.intersects(frames[b].bounds) { return false } }
            return true
        }
        guard clear(placed) else { return }
        func aligned(_ frames: [PipelinePlacedText]) -> Int { alignedPairs(frames, blocks, plan: plan, page: page) }
        for group in groups {
            let size = group.map { placed[$0].fontPixels }.min() ?? 0
            let cap = group.map { plan.caps[$0] }.min() ?? 0
            let candidates = PipelineCohort.steps.map { (cap * $0 * 4).rounded(.down) / 4 }.filter { $0 > size + 0.01 }
            for candidate in candidates {
                var trial = placed
                var reached = true
                for index in group {
                    let result = placeBlock(blocks[index], text: texts[index], page: page, obstacles: obstacles(index), placedFrames: [],
                                            source: plan.sources[index], cap: plan.caps[index], limit: candidate)
                    guard result.fontPixels >= candidate - 0.01, result.angle == nil else { reached = false; break }
                    trial[index] = result
                }
                guard reached else { continue }
                separate(&trial, group, blocks, sources: plan.sources, page: page, sideways: true)
                separate(&trial, group, blocks, sources: plan.sources, page: page, sideways: false)
                // Kept only when the shared lines still form as before (alignment outranks size).
                if clear(trial), aligned(trial) >= aligned(placed) {
                    placed = trial
                    break
                }
            }
        }
    }

    /// Frames side by side closer than `sideGap` em of their painted size move apart sideways, never re-wrapping:
    /// half each, or all on the side with room when the other meets its balloon edge, another balloon or
    /// another frame (rooms: the detected balloon, else panel, page; page 0011: two columns 2 px apart).
    /// Frames stacked on a shared left, centre or right edge move together, so the stack holds (page 0016).
    static func spaceApart(_ placed: inout [PipelinePlacedText], _ blocks: [PipelineBlock], sources: [CGFloat], page: CGRect) {
        guard sideGap > 0 else { return }
        let upright = placed.indices.filter { placed[$0].angle == nil }
        // Stacks: frames above one another, overlapping in x, on one shared edge.
        var stack = Array(placed.indices)
        func root(_ index: Int) -> Int { stack[index] == index ? index : root(stack[index]) }
        for a in upright {
            for b in upright where b > a {
                let one = placed[a].frame, two = placed[b].frame
                guard one.maxY <= two.minY + 0.5 || two.maxY <= one.minY + 0.5,
                      min(one.maxX, two.maxX) > max(one.minX, two.minX) else { continue }
                if abs(one.minX - two.minX) < 2 || abs(one.maxX - two.maxX) < 2 || abs(one.midX - two.midX) < 2 {
                    stack[root(a)] = root(b)
                }
            }
        }
        let members = Dictionary(grouping: upright, by: root)
        func room(_ index: Int) -> CGRect {
            (blocks[index].detectedBalloon?.insetBy(dx: -1, dy: -1) ?? blocks[index].panel ?? page).intersection(page)
        }
        func overlapY(_ a: CGRect, _ b: CGRect) -> Bool { min(a.maxY, b.maxY) - max(a.minY, b.minY) > 0.5 }
        // How far a stack can slide left (`-1`) or right (`1`) before a room edge or an obstacle.
        func free(_ group: [Int], _ side: CGFloat, except partner: [Int]) -> CGFloat {
            var most = CGFloat.greatestFiniteMagnitude
            for index in group {
                let frame = placed[index].frame, box = room(index)
                most = min(most, max(0, side < 0 ? frame.minX - box.minX : box.maxX - frame.maxX))
                var obstacles = placed.indices.filter { !group.contains($0) && !partner.contains($0) }.map { placed[$0].bounds }
                obstacles += blocks.indices.compactMap { other in
                    guard other != index, let balloon = blocks[other].detectedBalloon,
                          balloon != blocks[index].detectedBalloon else { return nil }
                    return balloon
                }
                for obstacle in obstacles where overlapY(frame, obstacle) {
                    if side < 0, obstacle.maxX <= frame.minX + 0.5 { most = min(most, frame.minX - obstacle.maxX) }
                    if side > 0, obstacle.minX >= frame.maxX - 0.5 { most = min(most, obstacle.minX - frame.maxX) }
                }
            }
            return max(0, most)
        }
        for _ in 0..<4 {
            var moved = false
            for a in upright {
                for b in upright where root(b) != root(a) {
                    let one = placed[a].frame, two = placed[b].frame
                    guard one.midX <= two.midX, overlapY(one, two), !one.intersects(two) else { continue }
                    let gap = sideGap * min(placed[a].fontPixels, placed[b].fontPixels)
                    let need = gap - (two.minX - one.maxX)
                    guard need > 0.5 else { continue }
                    let first = members[root(a)] ?? [a], second = members[root(b)] ?? [b]
                    let leftRoom = free(first, -1, except: second), rightRoom = free(second, 1, except: first)
                    var left = min(need / 2, leftRoom)
                    let right = min(need - left, rightRoom)
                    left = min(need - right, leftRoom)
                    guard left + right > 0.5 else { continue }
                    for index in first { placed[index].frame.origin.x -= left }
                    for index in second { placed[index].frame.origin.x += right }
                    moved = true
                }
            }
            if !moved { break }
        }
    }

    /// Width of the widest rectangle `height` tall, `margin` inside, centred in the `balloonRoundness` superellipse
    /// inscribed in `balloon` (fuller than an ellipse: lines run wider across a balloon, page 0028).
    static func balloonSpan(_ balloon: CGRect, height: CGFloat, margin: CGFloat) -> CGFloat {
        let t = min(1, (height + 2 * margin) / max(balloon.height, 1))
        return max(0, balloon.width * pow(1 - pow(t, balloonRoundness), 1 / balloonRoundness) - 2 * margin)
    }

    /// Every corner of `frame` lies inside the `balloonRoundness` superellipse inscribed in `balloon`, `margin` in from it.
    static func insideEllipse(_ frame: CGRect, _ balloon: CGRect, margin: CGFloat) -> Bool {
        let a = balloon.width / 2 - margin, b = balloon.height / 2 - margin
        guard a > 0, b > 0 else { return false }
        return [frame.minX, frame.maxX].allSatisfy { x in
            [frame.minY, frame.maxY].allSatisfy { y in
                pow(abs(x - balloon.midX) / a, balloonRoundness) + pow(abs(y - balloon.midY) / b, balloonRoundness) <= 1.0001
            }
        }
    }

    /// `frame` is `by` clear sideways of every frame in `others` it shares rows with, or no closer than `was` was.
    static func keepsClear(_ frame: CGRect, was: CGRect, from others: [CGRect], by clearance: CGFloat) -> Bool {
        func near(_ a: CGRect, _ b: CGRect) -> CGFloat? {
            guard min(a.maxY, b.maxY) > max(a.minY, b.minY) else { return nil }
            return max(b.minX - a.maxX, a.minX - b.maxX)
        }
        return others.allSatisfy { other in
            guard let after = near(frame, other) else { return true }
            return after >= min(clearance, near(was, other) ?? clearance) - 0.5
        }
    }

    /// Text alone in a detected balloon re-wraps to the balloon's full width at its size: the fewest lines whose
    /// frame, centred in the balloon, fits the ellipse inscribed in it `balloonMargin` em inside (the narrowest
    /// wrap of that count), clear of other frames (`sideGap` em sideways) (vertical-source balloons: 2-3 letter lines).
    static func fillBalloons(_ placed: inout [PipelinePlacedText], _ blocks: [PipelineBlock], texts: [MeasuredText], page: CGRect) {
        let counts = Dictionary(grouping: placed.indices.compactMap { blocks[$0].detectedBalloon.map { [$0.minX, $0.minY, $0.width, $0.height] } }) { $0 }
        for index in placed.indices {
            let current = placed[index], size = current.fontPixels
            guard let balloon = blocks[index].detectedBalloon?.intersection(page), !balloon.isNull, !current.vertical, current.angle == nil,
                  current.lines.count >= 2, counts[[balloon.minX, balloon.minY, balloon.width, balloon.height]]?.count ?? 0 <= 1
            else { continue }
            let stroke = strokeWidth(for: blocks[index], fontPixels: size), margin = balloonMargin * size
            var best: (fit: Fit, frame: CGRect)?
            var width = min(balloon.width - 2 * margin, max(current.frame.width, rowLineCap * size))
            while width > current.frame.width * 0.5 {
                let fit = horizontalFit(texts[index], size: size, width: width - 2 * stroke)
                width -= size / 4
                let w = fit.extent.width + 2 * stroke, h = fit.extent.height + 2 * stroke
                guard !fit.split, h <= balloon.height - 2 * margin, w <= balloonSpan(balloon, height: h, margin: margin) else { continue }
                if let found = best, fit.lines.count > found.fit.lines.count { break }
                best = (fit, CGRect(x: balloon.midX - w / 2, y: balloon.midY - h / 2, width: w, height: h))
            }
            guard let (fit, frame) = best, fit.lines.count < current.lines.count, page.contains(frame.insetBy(dx: 0.5, dy: 0.5)) else { continue }
            let others = placed.indices.filter { $0 != index }.map { placed[$0].bounds }
            guard !intersectsAny(frame, others),
                  keepsClear(frame, was: current.bounds, from: others, by: sideGap * size) else { continue }
            placed[index].frame = frame
            placed[index].lines = fit.lines
        }
    }

    /// Two or more frames side by side in one row (sharing most of their height, apart in x, one panel) share the row's
    /// width: each may slide and widen inside its own room (its balloon's clean row spans, else its lettering
    /// box; outside a balloon, out to the nearest other frame, source text or balloon, or the panel edge), the
    /// members stay `sideGap` apart in x order, and the tallest member takes its next, wider wrap first while
    /// the row allows it (page 0080: seven narrow balloons side by side, one or two words a line).
    /// Frames keep their size and at least their width; a balloon frame is centred in its balloon when it can be.
    static func spreadRows(_ placed: inout [PipelinePlacedText], _ blocks: [PipelineBlock], texts: [MeasuredText],
                           page: CGRect, sources: [CGFloat]) {
        let upright = placed.indices.filter { !placed[$0].vertical && placed[$0].angle == nil && !placed[$0].lines.isEmpty }
        var parent = Array(placed.indices)
        func root(_ index: Int) -> Int { parent[index] == index ? index : root(parent[index]) }
        for a in upright {
            for b in upright where b > a && blocks[a].panel == blocks[b].panel {
                let one = placed[a].frame, two = placed[b].frame
                if min(one.maxY, two.maxY) - max(one.minY, two.minY) > 0.5 * min(one.height, two.height) { parent[root(a)] = root(b) }
            }
        }
        for group in Dictionary(grouping: upright, by: root).values {
            let row = group.sorted { placed[$0].frame.minX < placed[$1].frame.minX }
            guard row.count >= 2, row.contains(where: { placed[$0].lines.count >= 2 }),
                  zip(row, row.dropFirst()).allSatisfy({ placed[$0].frame.maxX <= placed[$1].frame.minX + 0.5 }) else { continue }
            // Neighbours `sideGap` em apart (a row that cannot keep that at its present widths stays as it is).
            let clearance = sideGap * row.map { placed[$0].fontPixels }.max()!
            let gaps = Array(repeating: clearance, count: max(0, row.count - 1))
            let band = row.dropFirst().reduce(placed[row[0]].frame) { $0.union(placed[$1].frame) }
            let rest = placed.indices.filter { !row.contains($0) }
            let others = rest.map { placed[$0].bounds }
            // Outside balloons: the band's free run, `sideGap` clear of the rest.
            var left = ((blocks[row[0]].panel ?? page).intersection(page)).minX, right = ((blocks[row[0]].panel ?? page).intersection(page)).maxX
            var blocked = false
            let obstacles = (others + rest.map { blocks[$0].bounds } + rest.compactMap { blocks[$0].detectedBalloon })
                .map { $0.insetBy(dx: -clearance, dy: 0) }
            for obstacle in obstacles where min(obstacle.maxY, band.maxY) > max(obstacle.minY, band.minY) {
                if obstacle.maxX <= band.minX { left = max(left, obstacle.maxX) }
                else if obstacle.minX >= band.maxX { right = min(right, obstacle.minX) }
                else if row.contains(where: { blocks[$0].detectedBalloon == nil }) { blocked = true }
            }
            guard !blocked else { continue }
            // Each member's x room for a frame `height` tall (in a balloon: its inscribed width there; outside:
            // the band's free run), and the x its centre aims for.
            func room(_ i: Int, _ height: CGFloat) -> ClosedRange<CGFloat> {
                let index = row[i], frame = placed[index].frame
                guard let balloon = blocks[index].detectedBalloon else {
                    let edge = inner(page, source: blocks[index].bounds, em: placed[index].fontPixels)
                    return min(max(left, edge.minX), frame.minX)...max(min(right, edge.maxX), frame.maxX)
                }
                let half = balloonSpan(balloon, height: height, margin: balloonMargin * placed[index].fontPixels) / 2
                return min(balloon.midX - half, frame.minX)...max(balloon.midX + half, frame.maxX)
            }
            func aim(_ i: Int) -> CGFloat { blocks[row[i]].detectedBalloon?.midX ?? placed[row[i]].frame.midX }
            // Leftmost and rightmost x per member, or nil when the widths do not fit in order.
            func bounds(_ widths: [CGFloat], _ heights: [CGFloat]) -> (low: [CGFloat], high: [CGFloat])? {
                let rooms = row.indices.map { room($0, heights[$0]) }
                var low = rooms.map(\.lowerBound), high = row.indices.map { rooms[$0].upperBound - widths[$0] }
                for i in row.indices.dropFirst() { low[i] = max(low[i], low[i - 1] + widths[i - 1] + gaps[i - 1]) }
                for i in row.indices.dropLast().reversed() { high[i] = min(high[i], high[i + 1] - widths[i] - gaps[i]) }
                return row.indices.allSatisfy({ low[$0] <= high[$0] + 0.01 }) ? (low, high) : nil
            }
            // Each member's wider wraps, narrowest first, each with fewer lines than the one before.
            let options: [[(width: CGFloat, height: CGFloat, lines: [String])]] = row.map { index in
                let current = placed[index], size = current.fontPixels
                let stroke = strokeWidth(for: blocks[index], fontPixels: size)
                var found: [(width: CGFloat, height: CGFloat, lines: [String])] = []
                var width = current.frame.width, count = current.lines.count
                while width + size / 4 <= max(current.frame.width, rowLineCap * size), count > 1 {
                    width += size / 4
                    let fit = horizontalFit(texts[index], size: size, width: width - 2 * stroke)
                    guard !fit.split, fit.lines.count < count else { continue }
                    let height = fit.extent.height + 2 * stroke
                    guard height < current.frame.height - 0.5 else { continue }
                    found.append((max(current.frame.width, fit.extent.width + 2 * stroke), height, fit.lines))
                    count = fit.lines.count
                }
                return found
            }
            var choice = row.map { _ in -1 }
            var widths = row.map { placed[$0].frame.width }, heights = row.map { placed[$0].frame.height }
            guard bounds(widths, heights) != nil else { continue }
            while true {
                guard let next = row.indices.sorted(by: { heights[$0] > heights[$1] }).first(where: { member in
                    guard choice[member] + 1 < options[member].count else { return false }
                    var w = widths, h = heights
                    w[member] = options[member][choice[member] + 1].width
                    h[member] = options[member][choice[member] + 1].height
                    return bounds(w, h) != nil
                }) else { break }
                choice[next] += 1
                widths[next] = options[next][choice[next]].width
                heights[next] = options[next][choice[next]].height
            }
            guard choice.contains(where: { $0 >= 0 }), let (low, high) = bounds(widths, heights) else { continue }
            var trial = placed, end = -CGFloat.greatestFiniteMagnitude
            for (i, index) in row.enumerated() {
                let x = min(max(aim(i) - widths[i] / 2, low[i], end + (i > 0 ? gaps[i - 1] : 0)), high[i])
                trial[index].frame = CGRect(x: x, y: placed[index].frame.minY, width: widths[i], height: heights[i])
                if choice[i] >= 0 { trial[index].lines = options[i][choice[i]].lines }
                end = x + widths[i]
            }
            guard row.allSatisfy({ page.contains(trial[$0].frame.insetBy(dx: 0.5, dy: 0.5))
                && keepsClear(trial[$0].bounds, was: placed[$0].bounds, from: rest.map { placed[$0].bounds }, by: clearance) })
            else { continue }
            placed = trial
        }
    }

    /// Text in a detected balloon (S4 RF-DETR, `detectedBalloon`; text outside balloons stays) sits at that
    /// balloon's vertical centre: the frames sharing one balloon move together, unless they are taller than
    /// it or would land on another frame there.
    static func centreInBalloons(_ placed: inout [PipelinePlacedText], _ blocks: [PipelineBlock], page: CGRect) {
        let groups = Dictionary(grouping: placed.indices.filter { blocks[$0].detectedBalloon != nil && placed[$0].angle == nil }) {
            blocks[$0].detectedBalloon.map { [$0.minX, $0.minY, $0.width, $0.height] } ?? []
        }
        for (key, members) in groups.sorted(by: { $0.value[0] < $1.value[0] }) {
            let balloon = CGRect(x: key[0], y: key[1], width: key[2], height: key[3]).intersection(page)
            guard !balloon.isNull, let first = members.first else { continue }
            let union = members.dropFirst().reduce(placed[first].frame) { $0.union(placed[$1].frame) }
            guard union.height <= balloon.height else { continue }
            let dy = balloon.midY - union.midY
            guard abs(dy) > 0.5 else { continue }
            let others = placed.indices.filter { !members.contains($0) }.map { placed[$0].bounds }
            let moved = members.map { placed[$0].frame.offsetBy(dx: 0, dy: dy) }
            guard moved.allSatisfy({ page.contains($0.insetBy(dx: 0.5, dy: 0.5)) && !intersectsAny($0, others) }) else { continue }
            for (member, frame) in zip(members, moved) { placed[member].frame = frame }
        }
    }

    /// Sizes settled: a one-line source goes on one line where its box allows, and text re-wraps at its size
    /// with lines as wide as its box (`compact(wide:)`: the balloon, or outside one the widened lettering box)
    /// when that takes fewer lines and the new frame, centred where the old one was, stays in the box and
    /// clear of every other frame (page 0028: eight words in 7 lines of 59 px in a 120 px balloon).
    static func widen(_ placed: inout [PipelinePlacedText], _ blocks: [PipelineBlock], texts: [MeasuredText],
                      page: CGRect, sources: [CGFloat]) {
        for index in placed.indices {
            let block = blocks[index], current = placed[index]
            guard block.balloon != nil, !current.vertical, current.angle == nil, current.lines.count >= 2 else { continue }
            let others = placed.indices.filter { $0 != index }.map { placed[$0].bounds }
            // Line count first: frames re-wrap clear of others, and `spaceApart` then parts them sideways.
            func crowds(_ frame: CGRect) -> Bool { intersectsAny(frame, others) }
            // In a detected balloon a re-wrap stays inside the outline inscribed in it (`balloonOverflow` em past at most): clean row spans run on
            // past the outline where the page around is blank too (page 0063: 50 px out of each side).
            func holds(_ frame: CGRect) -> Bool {
                block.detectedBalloon.map { insideEllipse(frame, $0, margin: -balloonOverflow * current.fontPixels) } ?? true
            }
            // A frame stacked on a shared left / right / centre edge keeps that edge when it re-wraps (page 0222).
            let stacked = others.filter {
                ($0.maxY <= current.frame.minY + 0.5 || current.frame.maxY <= $0.minY + 0.5)
                    && min($0.maxX, current.frame.maxX) > max($0.minX, current.frame.minX)
            }
            func anchored(_ width: CGFloat) -> CGFloat {
                if stacked.contains(where: { abs($0.minX - current.frame.minX) < 2 }) { return current.frame.minX }
                if stacked.contains(where: { abs($0.maxX - current.frame.maxX) < 2 }) { return current.frame.maxX - width }
                return current.frame.midX - width / 2
            }
            // Where the frame lands on another, it slides sideways inside the box to the nearest clear spot
            // (page 0073: one line fits its balloon but, centred, overlapped the next column by a few px).
            func clear(_ frame: CGRect) -> CGRect? {
                guard crowds(frame) else { return frame }
                let gap = sideGap * current.fontPixels
                let xs = others.filter { min($0.maxY, frame.maxY) > max($0.minY, frame.minY) }
                    .flatMap { [$0.maxX + gap, $0.minX - gap - frame.width, $0.maxX, $0.minX - frame.width] }
                return xs.map { min(max($0, box.minX), box.maxX - frame.width) }
                    .map { CGRect(x: $0, y: frame.minY, width: frame.width, height: frame.height) }
                    .filter { !crowds($0) && box.insetBy(dx: -1, dy: -1).contains($0) }
                    .min { abs($0.minX - frame.minX) < abs($1.minX - frame.minX) }
            }
            // Outside a balloon nothing bounds the lettering box: it widens `outsideReach` em a side, stopping
            // at other source text, balloons and translations, inside the panel (page 0019: one word cut in two).
            let lettering = targetBox(block, page: page, source: sources[index], obstacles: [])
            var box = lettering
            if block.detectedBalloon == nil {
                let reach = outsideReach * sources[index]
                let blocked = others + blocks.indices.filter { $0 != index }.flatMap { other in
                    [blocks[other].bounds] + (blocks[other].detectedBalloon.map { [$0] } ?? [])
                }
                let wide = lettering.insetBy(dx: -reach, dy: 0).intersection(block.panel.map { $0.union(lettering) } ?? page)
                    .intersection(inner(page, source: block.bounds, em: current.fontPixels).union(lettering))
                box = clipExpansion(original: lettering, expanded: wide, obstacles: blocked)
                // No wider than `outsideGrowth` x the frame it had, about that frame's centre.
                let most = current.frame.width * outsideGrowth
                if box.width > most {
                    let x = min(max(current.frame.midX - most / 2, box.minX), box.maxX - most)
                    box = CGRect(x: x, y: box.minY, width: most, height: box.height)
                }
            }
            // One word a line: the box widens sideways up to `oneWordReach` source em a side, short of other
            // frames (`sideGap` clear), source text and other balloons (page 0073: three lines of one word).
            if current.lines.allSatisfy({ !$0.contains(" ") }) {
                let gap = sideGap * current.fontPixels
                let blocked = others.map { $0.insetBy(dx: -gap, dy: 0) } + blocks.indices.filter { $0 != index }.flatMap { other in
                    [blocks[other].bounds] + (blocks[other].detectedBalloon.flatMap { $0 == block.detectedBalloon ? nil : [$0] } ?? [])
                }
                let wide = box.insetBy(dx: -oneWordReach * sources[index], dy: 0)
                    .intersection(block.panel.map { $0.union(box) } ?? page).intersection(page)
                box = clipExpansion(original: box, expanded: wide, obstacles: blocked)
            }
            let stroke = strokeWidth(for: block, fontPixels: current.fontPixels)
            // One source line or column (pages 0015, 0019): one line at its size across its lettering box, centred
            // where the text was, when that fits and lands on no other frame (inside or outside a balloon).
            if block.lines.count == 1 {
                let line = horizontalFit(texts[index], size: current.fontPixels, width: .greatestFiniteMagnitude)
                let width = line.extent.width + 2 * stroke, height = line.extent.height + 2 * stroke
                if line.lines.count == 1, width <= box.width, height <= box.height {
                    let x = min(max(anchored(width), box.minX), box.maxX - width)
                    // A frame sharing its top with another (`alignStarts`) keeps that top; otherwise centred (page 0059).
                    let shared = others.contains { abs($0.minY - current.bounds.minY) < 0.5 }
                    let y = min(max(shared ? current.frame.minY : current.frame.midY - height / 2, box.minY), box.maxY - height)
                    if let frame = clear(CGRect(x: x, y: y, width: width, height: height)), holds(frame) {
                        placed[index].frame = frame
                        placed[index].lines = line.lines
                        continue
                    }
                }
            }
            // A rounded balloon: the fewest lines its row spans hold at this size, centred where the text was
            // (page 0008: one line fits the balloon's middle rows, not the rectangle inscribed in it).
            // The same top as before when the rows allow it (shared start lines hold), else centred.
            func span(_ centreY: CGFloat) -> (fit: Fit, top: CGFloat)? {
                block.rows.flatMap { spanFit(texts[index], size: current.fontPixels, rows: $0, centreY: centreY, stroke: stroke, whole: true) }
            }
            var spanned = span(current.frame.midY)
            if let first = spanned {
                let kept = current.frame.minY + stroke + first.fit.extent.height / 2
                if let again = span(kept), again.fit.lines.count == first.fit.lines.count,
                   abs(again.top - stroke - current.frame.minY) < 0.5 { spanned = again }
            }
            if let rows = block.rows, let (fit, top) = spanned, fit.lines.count < current.lines.count {
                let frame = CGRect(x: rows.centre - fit.extent.width / 2 - stroke, y: top - stroke,
                                   width: fit.extent.width + 2 * stroke, height: fit.extent.height + 2 * stroke)
                if page.contains(frame.insetBy(dx: 0.5, dy: 0.5)), !crowds(frame), holds(frame) {
                    placed[index].frame = frame
                    placed[index].lines = fit.lines
                    continue
                }
            }
            let full = horizontalFit(texts[index], size: current.fontPixels, width: max(1, box.width - 2 * stroke))
            guard !full.split, fits(full, in: CGSize(width: box.width - 2 * stroke, height: box.height - 2 * stroke)) else { continue }
            let wide = compact(full, text: texts[index], box: box, stroke: stroke, sourceHeight: block.bounds.height, wide: true)
            guard wide.lines.count < current.lines.count else { continue }
            // Same top and centre line as before, so shared start lines hold.
            let width = wide.extent.width + 2 * stroke, height = wide.extent.height + 2 * stroke
            let x = min(max(anchored(width), box.minX), box.maxX - width)
            guard let frame = clear(CGRect(x: x, y: current.frame.minY, width: width, height: height)),
                  box.insetBy(dx: -1, dy: -1).contains(frame), holds(frame) else { continue }
            placed[index].frame = frame
            placed[index].lines = wide.lines
        }
    }

    /// Balloon text still below its source size after `grow`: each family (a block outside families alone)
    /// tries the cohort steps above its size up to the smallest member source, largest first, with every
    /// member refitted in a box that may spill `layoutBalloonSpill` em past its balloon (stopping at other
    /// sources, balloons and every other frame). The first step every member reaches without losing an
    /// aligned pair is kept, so a family keeps one size (page 0016: a spilled line too wide to stay flush left).
    static func spill(_ placed: inout [PipelinePlacedText], _ blocks: [PipelineBlock], texts: [MeasuredText],
                      plan: PipelineCohort.Plan, page: CGRect, obstacles: (Int) -> [CGRect],
                      balloons: (Int) -> [CGRect]) {
        let inFamily = Set(plan.cohorts.joined())
        let groups = plan.cohorts + blocks.indices.filter { !inFamily.contains($0) }.map { [$0] }
        for group in groups where group.allSatisfy({ blocks[$0].detectedBalloon != nil && blocks[$0].balloon != nil }) {
            let size = group.map { placed[$0].fontPixels }.min() ?? 0
            let source = group.map { plan.sources[$0] }.min() ?? 0
            guard size < source - 0.5, group.allSatisfy({ placed[$0].angle == nil }) else { continue }
            let cap = group.map { plan.caps[$0] }.min() ?? 0
            let candidates = PipelineCohort.steps.map { (cap * $0 * 4).rounded(.down) / 4 }
                .filter { $0 > size + 0.01 && $0 <= source + 0.01 }
            for candidate in candidates {
                var trial = placed
                var reached = true
                for index in group {
                    let others = trial.indices.filter { $0 != index }.map { trial[$0].bounds }
                    let result = placeBlock(blocks[index], text: texts[index], page: page, obstacles: obstacles(index) + others,
                                            placedFrames: others, source: plan.sources[index], cap: plan.caps[index],
                                            limit: candidate, balloons: balloons(index), spill: true)
                    guard result.fontPixels >= candidate - 0.01, result.angle == nil, !intersectsAny(result.bounds, others),
                          result.lines.count <= placed[index].lines.count else { reached = false; break }
                    trial[index] = result
                }
                // Kept only when the shared lines and stack edges still form as before (alignment outranks size).
                if reached, alignedPairs(trial, blocks, plan: plan, page: page) >= alignedPairs(placed, blocks, plan: plan, page: page) {
                    placed = trial
                    break
                }
            }
        }
    }

    /// Shared start lines: chained upright blocks of one orientation and panel (tops within 0.75 em, and
    /// one size family (`cohorts`) or under 5 em apart) share the median centred start on their least-spread
    /// axis, clamped to every member's balloon (else panel); a member that collides there keeps its frame.
    /// The family link follows the legacy size clusters, which align a row of one size across a panel.
    static func alignStarts(_ placed: inout [PipelinePlacedText], _ blocks: [PipelineBlock], sources: [CGFloat], page: CGRect,
                            cohorts: [[Int]] = []) {
        var parent = Array(blocks.indices)
        var family = [Int: Int]()
        for (number, cohort) in cohorts.enumerated() { for index in cohort { family[index] = number } }
        func root(_ index: Int) -> Int { parent[index] == index ? index : root(parent[index]) }
        for a in blocks.indices {
            for b in blocks.indices where b > a && blocks[a].vertical == blocks[b].vertical && blocks[a].panel == blocks[b].panel {
                let one = blocks[a].bounds, two = blocks[b].bounds, em = min(sources[a], sources[b])
                let sameFamily = family[a] != nil && family[a] == family[b]
                if abs(one.minY - two.minY) <= 0.75 * em,
                   sameFamily || max(one.minX, two.minX) - min(one.maxX, two.maxX) < 5 * em {
                    parent[root(b)] = root(a)
                }
            }
        }
        for cluster in Dictionary(grouping: blocks.indices, by: root).values.sorted(by: { $0[0] < $1[0] }) {
            let group = cluster.filter { placed[$0].angle == nil }
            guard group.count >= 2 else { continue }
            let lefts = group.map { blocks[$0].bounds.minX }, tops = group.map { blocks[$0].bounds.minY }
            let top = lefts.max()! - lefts.min()! >= tops.max()! - tops.min()!
            func start(_ rect: CGRect) -> CGFloat { top ? rect.minY : rect.minX }
            func length(_ rect: CGRect) -> CGFloat { top ? rect.height : rect.width }
            let sourceStart = group.allSatisfy { blocks[$0].role == .narration && blocks[$0].balloon == nil }
            var members = group
            while members.count >= 2 {
                let anchor = PipelineCohort.median(members.map { index in
                    let source = blocks[index].bounds
                    return start(source) + (sourceStart ? 0 : (length(source) - length(placed[index].frame)) / 2)
                })
                var low = start(page), high = start(page) + length(page)
                var ranges = [Int: ClosedRange<CGFloat>]()
                for index in members {
                    let box = (blocks[index].balloon?.insetBy(dx: -1, dy: -1) ?? blocks[index].panel ?? page).intersection(page)
                    let lowest = start(box), highest = start(box) + length(box) - length(placed[index].frame)
                    ranges[index] = lowest...max(lowest, highest)
                    low = max(low, lowest)
                    high = min(high, highest)
                }
                // No shared line fits every member's balloon: the member whose balloon is farthest from the
                // line gives it up, and the rest still share one.
                guard low <= high else {
                    func miss(_ index: Int) -> CGFloat {
                        guard let range = ranges[index] else { return 0 }
                        return max(range.lowerBound - anchor, anchor - range.upperBound, 0) + (range.upperBound < range.lowerBound ? 1e6 : 0)
                    }
                    guard let worst = members.max(by: { miss($0) < miss($1) }) else { break }
                    members.removeAll { $0 == worst }
                    continue
                }
                var trial = placed
                for index in members {
                    if top { trial[index].frame.origin.y = min(high, max(low, anchor)) } else {
                        trial[index].frame.origin.x = min(high, max(low, anchor))
                    }
                }
                // A member that lands on other text pushes it and itself apart across the line (sideways for a
                // shared top), each inside its own balloon, before it gives up the line.
                if top { packRow(&trial, members, blocks, sources: sources, page: page) }
                separate(&trial, members, blocks, sources: sources, page: page, sideways: top)
                let colliding = members.filter { index in
                    intersectsAny(trial[index].bounds, trial.indices.filter { $0 != index }.map { trial[$0].bounds })
                }
                guard let far = colliding.max(by: { abs(start(placed[$0].frame) - anchor) < abs(start(placed[$1].frame) - anchor) })
                else { placed = trial; break }
                members.removeAll { $0 == far }
            }
        }
    }

    /// A shared top line whose frames overlap: the members and every upright frame across that line slide
    /// sideways together, in their current left-to-right order, each inside its own balloon (else panel,
    /// else page) and as little as it can, `layoutFrameGap` em apart when that fits, else touching. Pairwise
    /// pushes cannot clear a frame caught between two (page 0013: three balloons side by side).
    static func packRow(_ placed: inout [PipelinePlacedText], _ members: [Int], _ blocks: [PipelineBlock],
                        sources: [CGFloat], page: CGRect) {
        guard let first = members.first else { return }
        let band = members.dropFirst().reduce(placed[first].frame) { $0.union(placed[$1].frame) }
        let upright = placed.indices.filter { placed[$0].angle == nil }
        let row = upright.filter { index in
            members.contains(index) || (placed[index].frame.minY < band.maxY && placed[index].frame.maxY > band.minY
                && blocks[index].panel == blocks[first].panel)
        }.sorted { placed[$0].frame.midX < placed[$1].frame.midX }
        guard row.count >= 2, row.indices.dropFirst().contains(where: { placed[row[$0 - 1]].frame.maxX > placed[row[$0]].frame.minX })
        else { return }
        let rest = placed.indices.filter { !row.contains($0) }.map { placed[$0].bounds }
        func box(_ index: Int) -> CGRect {
            (blocks[index].balloon?.insetBy(dx: -1, dy: -1) ?? blocks[index].panel ?? page).intersection(page)
        }
        let em = row.map { sources[$0] }.min() ?? 0
        for gap in [PipelineTuning.current.layoutFrameGap * em, 0] {
            let widths = row.map { placed[$0].frame.width }
            var low = row.map { box($0).minX }, high = row.indices.map { box(row[$0]).maxX - widths[$0] }
            for i in row.indices.dropFirst() { low[i] = max(low[i], low[i - 1] + widths[i - 1] + gap) }
            for i in row.indices.dropLast().reversed() { high[i] = min(high[i], high[i + 1] - widths[i] - gap) }
            guard row.indices.allSatisfy({ low[$0] <= high[$0] + 0.01 }) else { continue }
            var xs: [CGFloat] = []
            for i in row.indices {
                var x = min(max(placed[row[i]].frame.minX, low[i]), high[i])
                if i > 0 { x = max(x, xs[i - 1] + widths[i - 1] + gap) }
                xs.append(x)
            }
            var trial = placed
            for (i, index) in row.enumerated() { trial[index].frame.origin.x = xs[i] }
            guard row.allSatisfy({ !intersectsAny(trial[$0].bounds, rest) }) else { continue }
            placed = trial
            return
        }
    }

    /// Pushes each member and the upright frame it overlaps apart along one axis (`sideways`: x, else y),
    /// half each, by `layoutFrameGap` em when that fits, else to touching. Each frame stays inside its own
    /// balloon (else panel, else page), takes no more of another block's balloon than it already did, and
    /// lands on no third frame; a pair that cannot part keeps its frames.
    static func separate(_ placed: inout [PipelinePlacedText], _ members: [Int], _ blocks: [PipelineBlock],
                         sources: [CGFloat], page: CGRect, sideways: Bool) {
        func box(_ index: Int) -> CGRect {
            (blocks[index].balloon?.insetBy(dx: -1, dy: -1) ?? blocks[index].panel ?? page).intersection(page)
        }
        func intrusion(_ rect: CGRect, _ index: Int) -> CGFloat {
            blocks.indices.reduce(0) { total, other in
                guard other != index, let balloon = blocks[other].balloon, balloon != blocks[index].balloon else { return total }
                let overlap = rect.intersection(balloon)
                return total + (overlap.isNull ? 0 : overlap.width * overlap.height)
            }
        }
        func shifted(_ rect: CGRect, _ by: CGFloat) -> CGRect {
            sideways ? rect.offsetBy(dx: by, dy: 0) : rect.offsetBy(dx: 0, dy: by)
        }
        func part(_ a: Int, _ b: Int, gap: CGFloat) -> Bool {
            let (first, second) = precedes(a, b, blocks, sideways: sideways) ? (a, b) : (b, a)
            let one = placed[first].frame, two = placed[second].frame
            let need = (sideways ? one.maxX - two.minX : one.maxY - two.minY) + gap
            guard need > 0 else { return true }
            let back = max(0, sideways ? one.minX - box(first).minX : one.minY - box(first).minY)
            let ahead = max(0, sideways ? box(second).maxX - two.maxX : box(second).maxY - two.maxY)
            guard back + ahead >= need - 0.01 else { return false }
            var left = min(need / 2, back), right = need - left
            if right > ahead { right = ahead; left = min(need - right, back) }
            let movedOne = shifted(one, -left), movedTwo = shifted(two, right)
            let rest = placed.indices.filter { $0 != first && $0 != second }.map { placed[$0].bounds }
            guard !intersectsAny(movedOne, rest), !intersectsAny(movedTwo, rest),
                  intrusion(movedOne, first) <= intrusion(one, first) + 0.5,
                  intrusion(movedTwo, second) <= intrusion(two, second) + 0.5 else { return false }
            placed[first].frame = movedOne
            placed[second].frame = movedTwo
            return true
        }
        for _ in 0..<4 {
            var moved = false
            for a in members where placed[a].angle == nil {
                for b in placed.indices where b != a && placed[b].angle == nil && placed[a].bounds.intersects(placed[b].bounds) {
                    let gap = PipelineTuning.current.layoutFrameGap * min(sources[a], sources[b])
                    if part(a, b, gap: gap) || part(a, b, gap: 0) { moved = true }
                }
            }
            if !moved { break }
        }
    }

    /// Whether `a` sits before `b` along the axis (left of it when `sideways`, else above): as their sources
    /// do, or, when the sources overlap on that axis by half the shorter one, in reading order (upright
    /// columns read right to left, so the earlier one sits right).
    static func precedes(_ a: Int, _ b: Int, _ blocks: [PipelineBlock], sideways: Bool) -> Bool {
        let one = blocks[a].bounds, two = blocks[b].bounds
        let low = sideways ? max(one.minX, two.minX) : max(one.minY, two.minY)
        let high = sideways ? min(one.maxX, two.maxX) : min(one.maxY, two.maxY)
        let shorter = sideways ? min(one.width, two.width) : min(one.height, two.height)
        if high - low < 0.5 * shorter {
            return sideways ? one.midX <= two.midX : one.midY <= two.midY
        }
        let earlier = (blocks[a].readingOrder, blocks[a].id) < (blocks[b].readingOrder, blocks[b].id)
        return sideways && blocks[a].vertical && blocks[b].vertical ? !earlier : earlier
    }

    /// Two painted areas side by side (or stacked) in the wrong order (`precedes`) trade places along that
    /// axis, keeping the gap between them, when both stay in their own balloon (else panel) and clear of
    /// every other area; with no room for that (a narrow balloon), they stack in reading order instead.
    /// Tilted text moves as its painted area (pages 0481, 0746, 0769: overlapping or tilted source boxes).
    static func keepReadingOrder(_ placed: inout [PipelinePlacedText], _ blocks: [PipelineBlock], page: CGRect) {
        func box(_ index: Int) -> CGRect {
            (blocks[index].balloon?.insetBy(dx: -1, dy: -1) ?? blocks[index].panel ?? page).intersection(page)
        }
        func move(_ index: Int, to area: CGRect) {
            let now = placed[index].bounds
            placed[index].frame = placed[index].frame.offsetBy(dx: area.minX - now.minX, dy: area.minY - now.minY)
        }
        for a in placed.indices {
            // Any panel: two blocks the panel split apart still read in order where their areas meet.
            for b in placed.indices where b > a {
                let one = placed[a].bounds, two = placed[b].bounds
                let rowOverlap = min(one.maxY, two.maxY) - max(one.minY, two.minY)
                let columnOverlap = min(one.maxX, two.maxX) - max(one.minX, two.minX)
                let sideways: Bool
                if rowOverlap > 0.3 * min(one.height, two.height), columnOverlap <= 0 { sideways = true }
                else if columnOverlap > 0.3 * min(one.width, two.width), rowOverlap <= 0 { sideways = false }
                else { continue }
                let aFirst = sideways ? one.minX < two.minX : one.minY < two.minY
                guard aFirst != precedes(a, b, blocks, sideways: sideways) else { continue }
                // `lead` should come first; it takes the earlier start, `trail` follows after the same gap.
                let (lead, trail) = aFirst ? (b, a) : (a, b)
                let early = aFirst ? one : two, late = aFirst ? two : one
                let gap = sideways ? late.minX - early.maxX : late.minY - early.maxY
                var leadArea = placed[lead].bounds, trailArea = placed[trail].bounds
                if sideways {
                    leadArea.origin.x = early.minX
                    trailArea.origin.x = early.minX + leadArea.width + gap
                } else {
                    leadArea.origin.y = early.minY
                    trailArea.origin.y = early.minY + leadArea.height + gap
                }
                let rest = placed.indices.filter { $0 != a && $0 != b }.map { placed[$0].bounds }
                func fits(_ first: CGRect, _ second: CGRect) -> Bool {
                    box(lead).contains(first.insetBy(dx: 0.5, dy: 0.5)) && box(trail).contains(second.insetBy(dx: 0.5, dy: 0.5)) &&
                        !intersectsAny(first, rest) && !intersectsAny(second, rest) && !first.intersects(second)
                }
                if !fits(leadArea, trailArea), sideways {
                    let space = PipelineTuning.current.layoutFrameGap * min(placed[lead].fontPixels, placed[trail].fontPixels)
                    let left = min(one.minX, two.minX), top = min(one.minY, two.minY)
                    leadArea = placed[lead].bounds
                    trailArea = placed[trail].bounds
                    leadArea.origin = CGPoint(x: max(left, box(lead).minX), y: top)
                    trailArea.origin = CGPoint(x: max(left, box(trail).minX), y: leadArea.maxY + space)
                }
                guard fits(leadArea, trailArea) else { continue }
                move(lead, to: leadArea)
                move(trail, to: trailArea)
            }
        }
    }

    enum StackEdge { case left, centre, right }

    /// How two horizontal source lines stacked under each other (gap under 3 em) line up: one left edge,
    /// one centre or one right edge (within 0.75 em) while the other two differ by 1.5 em or more.
    /// The legacy 'left' clusters mark the left case (pages 0016, 0636, 0692).
    static func stackEdge(_ one: CGRect, _ two: CGRect, em: CGFloat) -> StackEdge? {
        guard max(one.minY, two.minY) - min(one.maxY, two.maxY) < 3 * em else { return nil }
        let left = abs(one.minX - two.minX), centre = abs(one.midX - two.midX), right = abs(one.maxX - two.maxX)
        let near = 0.75 * em, far = 1.5 * em
        if left <= near, centre >= far { return .left }
        if right <= near, centre >= far { return .right }
        if centre <= near, left >= far { return .centre }
        return nil
    }

    /// Stacked lines of one panel (any size: a title over its lines, page 0016) that share an edge in the
    /// source (`stackEdge`) share it in the translation: the median source edge, clamped to every member's
    /// balloon (else panel); a member that collides there keeps its frame.
    static func alignStacks(_ placed: inout [PipelinePlacedText], _ blocks: [PipelineBlock], sources: [CGFloat], page: CGRect,
                            cohorts: [[Int]]) {
        for edge in [StackEdge.left, .right, .centre] {
            var parent = Array(blocks.indices)
            func root(_ index: Int) -> Int { parent[index] == index ? index : root(parent[index]) }
            for a in blocks.indices where !blocks[a].vertical && !placed[a].vertical && placed[a].angle == nil {
                for b in blocks.indices where b > a && !blocks[b].vertical && !placed[b].vertical && placed[b].angle == nil &&
                    blocks[a].panel == blocks[b].panel &&
                    stackEdge(blocks[a].bounds, blocks[b].bounds, em: min(sources[a], sources[b])) == edge {
                    parent[root(b)] = root(a)
                }
            }
            func value(_ rect: CGRect) -> CGFloat { edge == .left ? rect.minX : edge == .right ? rect.maxX : rect.midX }
            for cluster in Dictionary(grouping: blocks.indices, by: root).values.sorted(by: { $0[0] < $1[0] }) where cluster.count >= 2 {
                var members = cluster
                while members.count >= 2 {
                    let anchor = PipelineCohort.median(members.map { value(blocks[$0].bounds) })
                    var trial = placed
                    var fits = true
                    for index in members {
                        let box = (blocks[index].balloon?.insetBy(dx: -1, dy: -1) ?? blocks[index].panel ?? page).intersection(page)
                        let width = placed[index].frame.width
                        let x = edge == .left ? anchor : edge == .right ? anchor - width : anchor - width / 2
                        guard box.width >= width else { fits = false; break }
                        trial[index].frame.origin.x = min(box.maxX - width, max(box.minX, x))
                    }
                    guard fits else { break }
                    separate(&trial, members, blocks, sources: sources, page: page, sideways: false)
                    let colliding = members.filter { index in
                        intersectsAny(trial[index].bounds, trial.indices.filter { $0 != index }.map { trial[$0].bounds })
                    }
                    guard let far = colliding.max(by: { abs(value(placed[$0].frame) - anchor) < abs(value(placed[$1].frame) - anchor) })
                    else { placed = trial; break }
                    members.removeAll { $0 == far }
                }
            }
        }
    }

    static func isPaintable(_ block: PipelineBlock) -> Bool {
        guard block.role != .background, !PipelineRoleFilter.keepsSource(block), let text = block.translation else { return false }
        // As painted: markup-only text ("<br>", zero-width space) would erase the source and paint nothing.
        return !displayText(text).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Font

    struct FontMetrics: Sendable {
        let ascent: CGFloat
        let descent: CGFloat
    }

    static let referenceSize: CGFloat = 100

    /// Apple SD Gothic Neo Medium; bold lettering takes Heavy (Bold barely differs from Medium).
    static func font(size: CGFloat, bold: Bool = false) -> CTFont {
        CTFontCreateWithName((bold ? "AppleSDGothicNeo-Heavy" : "AppleSDGothicNeo-Medium") as CFString, size, nil)
    }

    static func isBold(_ block: PipelineBlock) -> Bool { block.style?.bold ?? false }

    static func metrics() -> FontMetrics {
        let font = font(size: referenceSize)
        return FontMetrics(ascent: CTFontGetAscent(font) / referenceSize, descent: CTFontGetDescent(font) / referenceSize)
    }

    static func strokeWidth(for block: PipelineBlock, fontPixels: CGFloat) -> CGFloat {
        if let style = block.style {
            guard style.strokeColor != nil, style.strokeWidth.isFinite, style.strokeWidth > 0 else { return 0 }
            // The source outline keeps its proportion to the lettering when the size changes.
            let scaled = style.fontPixels > 0 ? style.strokeWidth * fontPixels / style.fontPixels : style.strokeWidth
            return min(max(scaled, fontPixels * 0.035), fontPixels * 0.25)
        }
        return max(1, fontPixels / 12)
    }

    // MARK: - Measured text

    /// Words shaped once at `referenceSize`; all widths are in reference units.
    struct MeasuredText {
        struct Word {
            var text: String
            var width: CGFloat
            /// Grapheme strings and cumulative caret offsets, for over-long words.
            var characters: [String]
            var offsets: [CGFloat]
            /// `couples(previous word, this word)` within the paragraph (false for the first word).
            var couplesPrevious = false
            /// Per grapheme index: bit 0 a bad strict break before it, bit 1 a bad relaxed one (`breakFlags`).
            var breaks: [UInt8] = []
        }
        var paragraphs: [[Word]]
        var spaceWidth: CGFloat
        var characterCount: Int
        /// Korean phrase coupling, no lone trailing syllable, no line-initial suffix mark.
        var strict = true

        init(_ text: String, font: CTFont) {
            func line(_ string: String) -> CTLine {
                CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font
                ]))
            }
            spaceWidth = CGFloat(CTLineGetTypographicBounds(line(" "), nil, nil, nil))
            var count = 0
            paragraphs = text.components(separatedBy: .newlines).compactMap { paragraph in
                let words = Self.glued(paragraph.split(whereSeparator: { $0.isWhitespace || $0 == "\u{200B}" }).map(String.init))
                guard !words.isEmpty else { return nil }
                var measured = words.map { string in
                    let shaped = line(string)
                    var characters: [String] = []
                    var offsets: [CGFloat] = [0]
                    // Per-index caret queries are linear in the line, so long words read all carets in one pass.
                    let carets = string.utf16.count > Self.longWord ? Self.leadingCarets(shaped, length: string.utf16.count) : []
                    var location = 0
                    for character in string {
                        characters.append(String(character))
                        location += character.utf16.count
                        let caret = location < carets.count ? carets[location] : nil
                        offsets.append(caret ?? CTLineGetOffsetForStringIndex(shaped, location, nil))
                    }
                    count += characters.count
                    let width = CGFloat(CTLineGetTypographicBounds(shaped, nil, nil, nil))
                    offsets[offsets.count - 1] = width
                    return Word(text: string, width: width, characters: characters, offsets: offsets,
                                breaks: Self.breakFlags(characters))
                }
                for index in measured.indices.dropFirst() {
                    measured[index].couplesPrevious = Self.couples(measured[index - 1].text, measured[index].text)
                }
                return measured
            }
            characterCount = count
        }

        /// Words longer than this (UTF-16 units) take their caret offsets from one enumeration.
        static let longWord = 256

        /// Punctuation that must not begin a line; ellipses may (Korean lines often open with one).
        static let closing: Set<Character> = Set("!?,.:;~)]}」』）】〉》〕〙〛’”。、，．！？：；～")
        static let ellipses: Set<Character> = Set("…‥·・")
        /// Suffix marks and dashes stay with the ink before them.
        static let suffixMarks: Set<Character> = Set("♡♥❤♪♫♬♩☆★※†‡—–―─")
        static let determiners: Set<String> = ["몇", "한", "두", "세", "네", "각", "모든", "어떤", "무슨", "이런", "그런", "저런",
                                               "이", "그", "저", "못", "안", "더", "덜", "잘", "꼭", "좀"]
        static let dependentNouns = ["것", "거", "게", "걸", "건", "수", "줄", "데", "뿐", "때", "듯", "적", "척", "만큼", "대로", "채", "바", "리"]

        /// Two characters of one Latin word or number (a digit next to its grouping or decimal mark).
        static func joinsLatinOrNumber(_ a: Character, _ b: Character) -> Bool {
            func word(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber) }
            return (word(a) && word(b)) || (a.isNumber && ",.%".contains(b)) || (",.".contains(a) && b.isNumber)
        }

        /// Whether a break between `previous` and `next` would split a Korean phrase.
        static func couples(_ previous: String, _ next: String) -> Bool {
            if determiners.contains(previous) { return true }
            let stem = next.prefix { !closing.contains($0) && !ellipses.contains($0) }
            return dependentNouns.contains { stem.hasPrefix($0) && stem.count <= $0.count + 2 }
        }
        /// Punctuation that must not end a line (opening brackets and quotes).
        static let opening: Set<Character> = Set("([{「『（【〈《〔〘〚‘“")

        /// Joins a piece made only of punctuation to its neighbour (closing marks to the word
        /// before, opening marks to the word after) so a break never isolates it.
        static func glued(_ pieces: [String]) -> [String] {
            var result: [String] = []
            var pendingOpen: String?
            for piece in pieces {
                if piece.allSatisfy({ opening.contains($0) }) {
                    pendingOpen = pendingOpen.map { $0 + " " + piece } ?? piece
                    continue
                }
                let word = pendingOpen.map { $0 + " " + piece } ?? piece
                pendingOpen = nil
                let numeric = result.last.map { last in
                    last.allSatisfy { $0.isNumber || ",.%$".contains($0) } && word.count <= 3
                        && !word.contains { closing.contains($0) || ellipses.contains($0) }
                } ?? false
                if let last = result.last,
                   numeric || word.allSatisfy({ closing.contains($0) || ellipses.contains($0) || suffixMarks.contains($0) }) {
                    result[result.count - 1] = last + " " + word
                } else {
                    result.append(word)
                }
            }
            if let pendingOpen {
                if let last = result.last { result[result.count - 1] = last + " " + pendingOpen } else { result.append(pendingOpen) }
            }
            return result
        }

        /// Moves a split point off a bad break (closing mark first, opening mark last, ...): earlier when
        /// possible, else later; `end` is unchanged when neither helps.
        static func adjustedSplit(_ characters: [String], start: Int, end: Int, strict: Bool = true) -> Int {
            adjustedSplit(count: characters.count, start: start, end: end) { breaksBadly(characters, at: $0, strict: strict) }
        }

        /// `adjustedSplit` over a word's precomputed `breaks`.
        static func adjustedSplit(_ word: Word, start: Int, end: Int, strict: Bool) -> Int {
            let mask: UInt8 = strict ? 1 : 2
            return adjustedSplit(count: word.characters.count, start: start, end: end) { word.breaks[$0] & mask != 0 }
        }

        /// Bit 0: `breaksBadly(strict: true)`, bit 1: `breaksBadly(strict: false)`, per index below the count.
        static func breakFlags(_ characters: [String]) -> [UInt8] {
            characters.indices.map { index in
                guard index > 0 else { return 0 }
                return (breaksBadly(characters, at: index, strict: true) ? 1 : 0)
                    | (breaksBadly(characters, at: index, strict: false) ? 2 : 0)
            }
        }

        private static func adjustedSplit(count: Int, start: Int, end: Int, bad intrinsic: (Int) -> Bool) -> Int {
            func bad(_ index: Int) -> Bool { index > start && index < count && intrinsic(index) }
            guard bad(end) else { return end }
            var candidate = end
            while bad(candidate), candidate - 1 > start { candidate -= 1 }
            if !bad(candidate) { return candidate }
            candidate = end
            while bad(candidate), candidate < count { candidate += 1 }
            return bad(candidate) ? end : candidate
        }

        /// Whether a break before `characters[index]` (0 < index < count) is bad.
        private static func breaksBadly(_ characters: [String], at index: Int, strict: Bool) -> Bool {
            let next = characters[index].first.map { closing.contains($0) || (strict && suffixMarks.contains($0)) } ?? false
            let previous = characters[index - 1].last.map { opening.contains($0) } ?? false
            // Nor punctuation alone, nor a single trailing syllable of a word of three or more.
            let alone = characters[index...].allSatisfy { $0.allSatisfy { closing.contains($0) || ellipses.contains($0) } }
            let lone = strict && characters.count >= 3 && characters.count - index == 1
            let inside = strict && characters[index - 1].last.map { a in
                characters[index].first.map { b in Self.joinsLatinOrNumber(a, b) } ?? false
            } ?? false
            return next || previous || alone || lone || inside
        }

        /// First leading-edge caret offset reported for each UTF-16 index of `line`.
        static func leadingCarets(_ line: CTLine, length: Int) -> [CGFloat?] {
            var carets = [CGFloat?](repeating: nil, count: length + 1)
            CTLineEnumerateCaretOffsets(line) { offset, index, leadingEdge, _ in
                if leadingEdge, index >= 0, index < carets.count, carets[index] == nil { carets[index] = offset }
            }
            return carets
        }

        /// Widest single word, in reference units.
        var widestWord: CGFloat {
            paragraphs.lazy.flatMap { $0 }.map(\.width).max() ?? 0
        }

        /// Greedy word wrap with a limit (reference units) per line index; only over-long words split.
        func wrap(limits limit: (Int) -> CGFloat) -> (lines: [String], widest: CGFloat, widths: [CGFloat], split: Bool) {
            var widths: [CGFloat] = []
            var split = false
            var lines: [String] = []
            var widest: CGFloat = 0
            for paragraph in paragraphs {
                var current = ""
                var width: CGFloat = 0
                func flush() {
                    lines.append(current)
                    widths.append(width)
                    widest = max(widest, width)
                    current = ""
                    width = 0
                }
                var last: Word?
                var lastStart = ""
                var lastStartWidth: CGFloat = 0
                for word in paragraph {
                    defer { last = word }
                    if !current.isEmpty, width + spaceWidth + word.width <= limit(lines.count) {
                        lastStart = current
                        lastStartWidth = width
                        current += " " + word.text
                        width += spaceWidth + word.width
                        continue
                    }
                    // Korean phrase coupling: carry the previous word down when the pair fits a line.
                    if strict, word.couplesPrevious, let previous = last, current != previous.text,
                       current.hasSuffix(" " + previous.text), previous.width + spaceWidth + word.width <= limit(lines.count + 1) {
                        current = lastStart
                        width = lastStartWidth
                        flush()
                        current = previous.text + " " + word.text
                        width = previous.width + spaceWidth + word.width
                        lastStart = previous.text
                        lastStartWidth = previous.width
                        continue
                    }
                    if !current.isEmpty { flush() }
                    lastStart = ""
                    lastStartWidth = 0
                    if word.width <= limit(lines.count) {
                        current = word.text
                        width = word.width
                        continue
                    }
                    // Over-long word: split between graphemes, at least one per line.
                    split = true
                    var start = 0
                    while start < word.characters.count {
                        var end = start + 1
                        while end < word.characters.count, word.offsets[end + 1] - word.offsets[start] <= limit(lines.count) { end += 1 }
                        end = Self.adjustedSplit(word, start: start, end: end, strict: strict)
                        current = word.characters[start..<end].joined()
                        width = word.offsets[end] - word.offsets[start]
                        if end < word.characters.count { flush() }
                        start = end
                    }
                }
                if !current.isEmpty { flush() }
            }
            return (lines, widest, widths, split)
        }

        /// Vertical columns of `cells` characters; words split only when longer. A space is half a cell.
        func columns(cells: Int) -> [String] {
            guard cells > 0 else { return [] }
            var result: [String] = []
            for paragraph in paragraphs {
                var current: [String] = []
                var used: CGFloat = 0
                for word in paragraph {
                    let length = CGFloat(word.characters.count)
                    if !current.isEmpty, used + 0.5 + length <= CGFloat(cells) {
                        current.append(" ")
                        current.append(contentsOf: word.characters)
                        used += 0.5 + length
                        continue
                    }
                    if !current.isEmpty { result.append(current.joined()); current = []; used = 0 }
                    var start = 0
                    while word.characters.count - start > cells {
                        let end = Self.adjustedSplit(word, start: start, end: start + cells, strict: strict)
                        result.append(word.characters[start..<end].joined())
                        start = end
                    }
                    current = Array(word.characters[start...])
                    used = CGFloat(current.count)
                }
                if !current.isEmpty { result.append(current.joined()) }
            }
            return result
        }
    }

    struct Fit {
        var size: CGFloat
        var lines: [String]
        /// Text block extent, excluding stroke.
        var extent: CGSize
        var vertical: Bool
        /// A word is split between lines.
        var split = false
    }

    static func horizontalFit(_ text: MeasuredText, size: CGFloat, width: CGFloat) -> Fit {
        let scale = size / referenceSize
        let limit = max(width * widthSlack, 1) / scale
        let wrapped = text.wrap(limits: { _ in limit })
        let extent = CGSize(width: wrapped.widest * scale, height: (CGFloat(wrapped.lines.count - 1) * lineHeightEm + inkHeightEm) * size)
        return Fit(size: size, lines: wrapped.lines, extent: extent, vertical: false, split: wrapped.split)
    }

    static func verticalFit(_ text: MeasuredText, size: CGFloat, height: CGFloat) -> Fit {
        let cells = max(1, Int(height / (size * verticalAdvanceEm)))
        let columns = text.columns(cells: cells)
        let longest = columns.map { CGFloat($0.count) }.max() ?? 0
        // Columns advance by the line height; the last one only needs its 1 em glyph width.
        let extent = CGSize(width: columns.isEmpty ? 0 : (CGFloat(columns.count - 1) * lineHeightEm + 1) * size,
                            height: longest * size * verticalAdvanceEm)
        return Fit(size: size, lines: columns, extent: extent, vertical: true)
    }

    private static func fits(_ fit: Fit, in box: CGSize) -> Bool {
        fit.extent.width <= box.width + 0.01 && fit.extent.height <= box.height + 0.01 && !fit.lines.isEmpty
    }

    /// Largest quarter-pixel size in [minimum, maximum] that fits, or nil.
    static func largestFit(_ text: MeasuredText, box: CGSize, vertical: Bool, minimum: CGFloat, maximum: CGFloat) -> Fit? {
        func probe(_ size: CGFloat) -> Fit {
            vertical ? verticalFit(text, size: size, height: box.height) : horizontalFit(text, size: size, width: box.width)
        }
        guard let size = NativeTranslationFontFitSearch.largestFitting(
            minimum: minimum, maximum: max(minimum, maximum), fits: { fits(probe($0), in: box) }
        ) else { return nil }
        return probe(size)
    }

    // MARK: - Boxes

    /// Grows `original` to `expanded`, stopping each side at obstacles entirely on that side.
    static func clipExpansion(original: CGRect, expanded: CGRect, obstacles: [CGRect]) -> CGRect {
        var minX = expanded.minX, maxX = expanded.maxX, minY = expanded.minY, maxY = expanded.maxY
        for obstacle in obstacles where !obstacle.isNull && obstacle.intersects(expanded)
            && !obstacle.intersects(original) {
            let candidate = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            guard obstacle.intersects(candidate) else { continue }
            // Cut the side that loses the least area.
            var options: [(CGFloat, Int)] = []
            if obstacle.minX >= original.maxX { options.append(((maxX - obstacle.minX) * (maxY - minY), 0)) }
            if obstacle.maxX <= original.minX { options.append(((obstacle.maxX - minX) * (maxY - minY), 1)) }
            if obstacle.minY >= original.maxY { options.append(((maxY - obstacle.minY) * (maxX - minX), 2)) }
            if obstacle.maxY <= original.minY { options.append(((obstacle.maxY - minY) * (maxX - minX), 3)) }
            guard let side = options.min(by: { $0.0 < $1.0 })?.1 else { continue }
            switch side {
            case 0: maxX = min(maxX, obstacle.minX)
            case 1: minX = max(minX, obstacle.maxX)
            case 2: maxY = min(maxY, obstacle.minY)
            default: minY = max(minY, obstacle.maxY)
            }
        }
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    static func sourcePixels(_ block: PipelineBlock) -> CGFloat {
        if let size = block.style?.fontPixels, size.isFinite, size > 0 { return size }
        // Fallback: line thickness (column width or row height) is about 1.1 em.
        let thickness = block.lines.map { block.vertical ? $0.bounds.width : $0.bounds.height }.sorted()
        if !thickness.isEmpty { return max(floorPixels, thickness[thickness.count / 2] / 1.1) }
        return max(floorPixels, min(block.bounds.width, block.bounds.height) / 3)
    }

    static func targetBox(_ block: PipelineBlock, page: CGRect, source: CGFloat, obstacles: [CGRect]) -> CGRect {
        let bounds = block.bounds.intersection(page)
        if let balloon = block.balloon?.intersection(page), !balloon.isNull,
           balloon.width >= 8, balloon.height >= 8 {
            // Interior is already inside the outline; keep a breathing inset.
            let inset = min(balloon.width, balloon.height) * PipelineTuning.current.layoutBalloonInset
            return balloon.insetBy(dx: inset, dy: inset)
        }
        let base = bounds.isNull ? CGRect(x: page.midX, y: page.midY, width: 1, height: 1) : bounds
        let margin = min(24, max(4, source * marginRatio))
        let expanded = base.insetBy(dx: -margin, dy: -margin).intersection(page)
        return clipExpansion(original: base, expanded: expanded, obstacles: obstacles)
    }

    // MARK: - Display text

    /// The translation as painted: provider line-break markup becomes a space, spaces collapse, a
    /// long-vowel mark after Hangul becomes a tilde and a stray sokuon is dropped; newlines stay.
    static func displayText(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.value >= 0x80 || $0 == "<" || $0 == "|" }) else { return text }
        // Each pattern runs only when its required character is present.
        func has(_ unit: UInt8, _ string: String) -> Bool { string.utf8.contains(unit) }
        var result = has(0x3C, text)
            ? text.replacingOccurrences(of: "<br\\s*/?>", with: " ", options: [.regularExpression, .caseInsensitive]) : text
        let hangul = result.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) }
        result = String(String.UnicodeScalarView(result.unicodeScalars.map { scalar -> Unicode.Scalar in
            switch scalar.value {
            case 0x2028, 0x2029, 0x200B, 0x2800, 0xFEFF: " "
            case 0x7C where hangul: " "
            default: scalar
            }
        }))
        if hangul {
            if result.unicodeScalars.contains(where: { $0 == "ー" || $0 == "ｰ" }) {
                result = result.replacingOccurrences(of: "(?<=[가-힣])[ーｰ]+", with: "~", options: .regularExpression)
            }
            // A slash marking a source line break ("중에/숨기고"); kept next to Latin letters or digits ("1/2").
            if has(0x2F, result) {
                result = result.replacingOccurrences(of: "(?<![A-Za-z0-9] ?)/(?! ?[A-Za-z0-9])", with: " ", options: .regularExpression)
            }
            let kana = result.unicodeScalars.filter { (0x3040...0x30FF).contains($0.value) }
            if !kana.isEmpty, kana.allSatisfy({ $0 == "っ" || $0 == "ッ" }) {
                result = result.replacingOccurrences(of: "[っッ]", with: "", options: .regularExpression)
            }
        }
        // The collapse needs two adjacent spaces or tabs.
        var blank = false, run = false
        for unit in result.utf8 {
            let space = unit == 0x20 || unit == 0x09
            if space && run { blank = true; break }
            run = space
        }
        if blank { result = result.replacingOccurrences(of: "[ \\t]{2,}", with: " ", options: .regularExpression) }
        return result.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
    }

    // MARK: - Per block

    private static func measured(_ block: PipelineBlock) -> MeasuredText {
        MeasuredText(displayText(PipelineTranslationLengthCap.capped(block.translation ?? "", sourceText: block.sourceText)),
                     font: font(size: referenceSize, bold: isBold(block)))
    }

    /// Earlier frames keep `layoutFrameGap` em of clear space around this block when that costs no size;
    /// otherwise it may touch them (never overlap).
    private static func placeBlock(_ block: PipelineBlock, text: MeasuredText, page: CGRect, obstacles: [CGRect],
                                   placedFrames: [CGRect], source: CGFloat, cap: CGFloat,
                                   limit: CGFloat? = nil, balloons: [CGRect] = [], spill: Bool = false,
                                   splitWords: Bool = false) -> PipelinePlacedText {
        let gap = PipelineTuning.current.layoutFrameGap * source
        let tight = placeBlockOnce(block, text: text, page: page, obstacles: obstacles, placedFrames: placedFrames,
                                   source: source, cap: cap, limit: limit, balloons: balloons, spill: spill, splitWords: splitWords)
        guard gap > 0, !placedFrames.isEmpty else { return tight }
        let spaced = placeBlockOnce(block, text: text, page: page, obstacles: obstacles,
                                    placedFrames: placedFrames.map { $0.insetBy(dx: -gap, dy: -gap) },
                                    source: source, cap: cap, limit: limit, balloons: balloons, spill: spill, splitWords: splitWords)
        return spaced.fontPixels >= tight.fontPixels - 0.01 ? spaced : tight
    }

    private static func placeBlockOnce(_ block: PipelineBlock, text: MeasuredText, page: CGRect, obstacles: [CGRect],
                                       placedFrames: [CGRect], source: CGFloat, cap: CGFloat,
                                       limit: CGFloat? = nil, balloons: [CGRect] = [], spill allowed: Bool = false,
                                       splitWords: Bool = false) -> PipelinePlacedText {
        // `cap` sets the box rules (stroke, tall-paragraph width); `limit` only lowers the largest size,
        // so a family re-fit below the cap keeps the box its first fit had.
        var maximum = min(cap, limit ?? cap)
        let target = targetBox(block, page: page, source: source, obstacles: obstacles)

        func strokeInset(_ size: CGFloat) -> CGFloat { strokeWidth(for: block, fontPixels: size) }
        var loose = text
        loose.strict = false
        var active = text
        func fit(in box: CGRect) -> Fit? {
            var chosen = fit(in: box, text: text), base = text
            if let strictSize = chosen?.size, let relaxed = fit(in: box, text: loose),
               !(strictSize >= relaxed.size * strictRuleRatio) {
                chosen = relaxed
                base = loose
            }
            active = base
            return chosen
        }
        func fit(in box: CGRect, text: MeasuredText) -> Fit? {
            let inset = strokeInset(cap)
            var inner = CGSize(width: max(1, box.width - 2 * inset), height: max(1, box.height - 2 * inset))
            // A tall paragraph in a balloon is not flattened (lines within `layoutTallWidth` source widths).
            if block.balloon != nil, block.bounds.height >= block.bounds.width * 1.4 {
                inner.width = min(inner.width, max(block.bounds.width * PipelineTuning.current.layoutTallWidth, cap * 3.5,
                                                   text.widestWord * cap / referenceSize))
            }
            guard var horizontal = largestFit(text, box: inner, vertical: false, minimum: floorPixels, maximum: maximum) else {
                return verticalOption(in: inner, horizontal: nil, text: text)
            }
            // Prefer whole words unless that costs much more than splitting. Judged at the cap's fit, so a
            // lower `limit` makes the same choice as the first fit (a family re-fit never shrinks further).
            let widest = text.widestWord
            let free = maximum < cap ? largestFit(text, box: inner, vertical: false, minimum: floorPixels, maximum: cap) ?? horizontal : horizontal
            if widest > 0, free.lines.count > 1, !splitWords {
                let whole = inner.width * widthSlack * referenceSize / widest
                if whole < free.size, whole >= max(floorPixels, free.size * wholeWordRatio),
                   let unsplit = largestFit(text, box: inner, vertical: false, minimum: floorPixels, maximum: min(whole, maximum)) {
                    horizontal = unsplit
                }
            }
            // A one-line source (a title) stays one line unless that costs more than `layoutOneLine` of the
            // wrapped size (default 0: always one line when it fits at all); wrapped, it grows no larger than
            // `oneLineWrapCap` x its source size.
            let keep = PipelineTuning.current.layoutOneLine
            if keep < 1, !block.vertical, block.lines.count == 1, horizontal.lines.count > 1, !horizontal.vertical {
                let wrapCap = max(floorPixels, source * oneLineWrapCap)
                if let size = NativeTranslationFontFitSearch.largestFitting(
                    minimum: max(floorPixels, min(horizontal.size, wrapCap) * keep), maximum: horizontal.size, fits: {
                        let line = horizontalFit(text, size: $0, width: inner.width)
                        return line.lines.count == 1 && fits(line, in: inner)
                    }) {
                    return horizontalFit(text, size: size, width: inner.width)
                }
                if horizontal.size > wrapCap + 0.01,
                   let capped = largestFit(text, box: inner, vertical: false, minimum: floorPixels, maximum: wrapCap) {
                    horizontal = capped
                }
            }
            return verticalOption(in: inner, horizontal: horizontal, text: text) ?? horizontal
        }
        // A vertical source switches to columns when the horizontal fit degenerated into a stack,
        // or in a very tall, narrow box where horizontal would be < 2/3 the vertical size.
        func verticalOption(in inner: CGSize, horizontal: Fit?, text: MeasuredText) -> Fit? {
            guard block.vertical, inner.height >= inner.width * 1.5 else { return nil }
            let stacked = horizontal.map(isStacked) ?? false
            guard stacked || (inner.height >= inner.width * 3 && text.characterCount <= 24) else { return nil }
            guard let vertical = largestFit(text, box: inner, vertical: true, minimum: floorPixels, maximum: maximum) else {
                return nil
            }
            if let horizontal {
                if stacked ? vertical.size < horizontal.size * stackedVerticalRatio : horizontal.size * 1.5 >= vertical.size {
                    return nil
                }
            }
            return vertical
        }

        // Only the part of the box that earlier frames leave free.
        let start = carve(target, around: placedFrames, page: page)
        var box = start
        var chosen = fit(in: box)
        if chosen == nil {
            let bounds = block.bounds.intersection(page)
            let anchor = start != target || bounds.isNull ? start : bounds
            for step in 1...6 {
                let dx = start.width * 0.2 * CGFloat(step) + source * CGFloat(step)
                let dy = start.height * 0.1 * CGFloat(step)
                let expanded = start.insetBy(dx: -dx, dy: -dy).intersection(block.panel.map { $0.union(start) } ?? page)
                    .intersection(page)
                box = clipExpansion(original: anchor, expanded: expanded, obstacles: obstacles).union(start)
                if let found = fit(in: box) { chosen = found; break }
            }
        }
        // Balloon text below its source size spills past the balloon (`layoutBalloonSpill` em a side),
        // stopping at other sources, balloons and frames, inside the panel; it grows at most to the source size.
        // A fit that went vertical or cut a word to one letter spills at most `spillShare` of the balloon's width
        // a side (page 0078: a 235 px title spilled 134 px a side once its column was set flat).
        let columnLike = chosen.map { $0.vertical || ($0.split && $0.lines.contains { $0.filter { $0 != " " }.count < 2 }) } ?? false
        let spill = !allowed ? 0 : columnLike ? min(PipelineTuning.current.layoutBalloonSpill * source,
                                                    spillShare * (block.detectedBalloon?.width ?? .greatestFiniteMagnitude))
            : PipelineTuning.current.layoutBalloonSpill * source
        if spill > 0, block.balloon != nil, box == start, let small = chosen, small.size < min(maximum, source) - 0.5 {
            let wide = start.insetBy(dx: -spill, dy: -spill).intersection(block.panel.map { $0.union(start) } ?? page)
                .intersection(page)
            let grown = clipExpansion(original: start, expanded: wide, obstacles: obstacles + placedFrames + balloons)
            let kept = (maximum, active)
            maximum = min(maximum, max(source, small.size))
            if grown.width > start.width + 0.5 || grown.height > start.height + 0.5,
               let found = fit(in: grown), found.size > small.size + 0.5, found.lines.count <= small.lines.count {
                chosen = found
                box = grown
            } else {
                active = kept.1
            }
            maximum = kept.0
        }
        // Never vertical: a fit that turned vertical (a narrow source column, a tall narrow balloon) is set in
        // horizontal lines instead, in its box widened sideways up to `horizontalReach` source em (free text only), stopping at other sources and frames, at the largest size where every line holds two or more
        // letters (a word may split between syllables) (page 0073: one syllable a cell down a narrow column).
        var flattened = false
        // A long thin single column outside a detected balloon on an all-narration page stays one column, as tall
        // as the panel lets it run (page 0099: 34 x 599 and 50 x 457 px; not on pages 0002 and 0083).
        // So does a single column in a panel strip under `narrowPanel` source em wide (page 0146: 58 px white-on-black strips).
        let strip = block.panel.map { $0.width < narrowPanel * source } ?? false
        let keepColumn = block.vertical && block.detectedBalloon == nil && block.lines.count == 1
            && (strip || (block.keepsColumn == true && block.bounds.height >= columnAspect * block.bounds.width))
        if keepColumn {
            let tall = box.insetBy(dx: -0.5 * source, dy: -page.height).intersection(block.panel.map { $0.union(box) } ?? page)
                .intersection(page)
            let grown = clipExpansion(original: box, expanded: tall, obstacles: obstacles + placedFrames + balloons)
            let inset = strokeInset(cap)
            let room = CGSize(width: max(1, grown.width - 2 * inset), height: max(1, grown.height - 2 * inset))
            for candidate in [text, loose] {
                guard let size = NativeTranslationFontFitSearch.largestFitting(minimum: floorPixels, maximum: max(floorPixels, maximum), fits: {
                    let column = verticalFit(candidate, size: $0, height: room.height)
                    return column.lines.count == 1 && fits(column, in: room)
                }) else { continue }
                chosen = verticalFit(candidate, size: size, height: room.height)
                active = candidate
                box = grown
                break
            }
        }
        // Also a horizontal fit that cut a word down to a one-letter line (page 0829: 3, 1, 3 letters).
        if let column = chosen, !(keepColumn && column.vertical), column.vertical
            || (column.split && column.lines.contains { $0.filter { $0 != " " }.count < 2 }) {
            // A panel under `narrowPanel` source em wide (a thin strip) does not hold the lines in (page 0146: 58 px).
            let panel = block.panel.flatMap { $0.width >= narrowPanel * source ? $0.union(box) : nil } ?? page
            let wide = box.insetBy(dx: -horizontalReach * source, dy: 0).intersection(panel)
                .intersection(inner(page, source: block.bounds, em: source).union(box))
            // Text in a detected balloon stays inside it, spill or not (page 0078: a title ran 466 px out of its balloon).
            let grown = block.detectedBalloon != nil ? start
                : clipExpansion(original: box, expanded: wide, obstacles: obstacles + placedFrames + balloons)
            let inset = strokeInset(cap)
            let room = CGSize(width: max(1, grown.width - 2 * inset), height: max(1, grown.height - 2 * inset))
            for candidate in [text, loose] {
                guard let size = NativeTranslationFontFitSearch.largestFitting(minimum: floorPixels, maximum: max(floorPixels, maximum), fits: {
                    let flat = horizontalFit(candidate, size: $0, width: room.width)
                    return fits(flat, in: room) && (flat.lines.count == 1 || flat.lines.allSatisfy { $0.filter { $0 != " " }.count >= 2 })
                }) else { continue }
                chosen = horizontalFit(candidate, size: size, width: room.width)
                active = candidate
                box = grown
                flattened = true
                break
            }
        }
        var fitted: Fit
        if let chosen {
            fitted = compact(chosen, text: active, box: box, stroke: strokeInset(chosen.size), sourceHeight: block.bounds.height)
            // Compaction keeps a flattened column's two-letter lines.
            if flattened, fitted.lines.contains(where: { $0.filter { $0 != " " }.count < 2 }) { fitted = chosen }
        } else {
            // Floor size, allowed to overflow the grown box vertically.
            let inset = strokeInset(floorPixels)
            var size = floorPixels
            var candidate = horizontalFit(active, size: size, width: max(1, box.width - 2 * inset))
            var guardCount = 0
            while candidate.extent.height + 2 * inset > page.height || candidate.extent.width + 2 * inset > page.width,
                  guardCount < 6 {
                size /= 2
                candidate = horizontalFit(active, size: size, width: min(page.width, max(box.width, page.width / 2)))
                guardCount += 1
            }
            fitted = candidate
        }

        var current = fitted
        let anchor = CGPoint(x: block.bounds.midX, y: block.bounds.midY)
        var frame = frameFor(current, in: box, stroke: strokeInset(current.size), page: page, anchor: anchor)
        // Rounded balloon: lines as wide as the clean row spans allow, when that is >= 3% larger.
        var shaped = false
        let oneLine = PipelineTuning.current.layoutOneLine < 1 && !block.vertical && block.lines.count == 1 && fitted.lines.count == 1
        if let rows = block.rows, !fitted.vertical, !oneLine, !flattened, box == target, target == start {
            let whole = active.widestWord * fitted.size / referenceSize <= (box.width - 2 * strokeInset(fitted.size)) * widthSlack
            // A fit that cuts a word first looks for whole words along the row spans, at nearly its size or larger.
            let rescue = PipelineTuning.current.layoutSpanWhole
            var unsplit = false
            if rescue > 0, fitted.split,
               NativeTranslationFontFitSearch.largestFitting(minimum: fitted.size * rescue, maximum: maximum, fits: {
                   spanFit(active, size: $0, rows: rows, centreY: anchor.y, stroke: strokeInset($0), whole: true) != nil
               }) != nil {
                unsplit = true
            }
            func probe(_ size: CGFloat) -> (fit: Fit, top: CGFloat)? {
                spanFit(active, size: size, rows: rows, centreY: anchor.y, stroke: strokeInset(size), whole: whole || unsplit)
            }
            if let size = NativeTranslationFontFitSearch.largestFitting(minimum: fitted.size * (unsplit ? rescue : 1.03), maximum: maximum,
                                                                         fits: { probe($0) != nil }),
               let found = probe(size) {
                let stroke = strokeInset(size)
                let candidate = CGRect(x: rows.centre - found.fit.extent.width / 2 - stroke, y: found.top - stroke,
                                       width: found.fit.extent.width + 2 * stroke, height: found.fit.extent.height + 2 * stroke)
                if page.contains(candidate.insetBy(dx: 0.5, dy: 0.5)), !intersectsAny(candidate, placedFrames) {
                    current = found.fit
                    fitted = found.fit
                    frame = candidate
                    shaped = true
                }
            }
        }
        if !shaped, intersectsAny(frame, placedFrames) {
            // Bounded overlap resolution: alternate anchors in the box, then shrink.
            var resolved = false
            for attempt in 0...4 {
                if attempt > 0 {
                    let size = max(min(floorPixels, current.size), current.size * 0.85)
                    guard size < current.size else { break }
                    current = current.vertical ? verticalFit(active, size: size, height: box.height)
                        : horizontalFit(active, size: size, width: box.width - 2 * strokeInset(size))
                }
                let stroke = strokeInset(current.size)
                if let free = alignedFrames(current, in: box, stroke: stroke, page: page)
                    .first(where: { !intersectsAny($0, placedFrames) }) {
                    frame = free
                    resolved = true
                    break
                }
            }
            if !resolved {
                current = fitted
                frame = frameFor(current, in: box, stroke: strokeInset(current.size), page: page, anchor: anchor)
            }
        }
        var placed = PipelinePlacedText(blockID: block.id, frame: frame, fontPixels: current.size,
                                  vertical: current.vertical, lines: current.lines)
        // Tilted source: the text at the source tilt when that costs <= 10% of the size and stays clear.
        // A vertical source leaning under `uprightLean` (a column drawn slightly off plumb) sets its horizontal lines
        // upright (page 0156: a 3.7 degree lean tilted the translation).
        let lean = shaped ? 0 : PipelineRotation.angle(block)
        let angle = block.vertical && abs(lean) < uprightLean ? 0 : lean
        if angle != 0, !current.vertical {
            let stroke = strokeInset(current.size)
            let inner = CGSize(width: box.width - 2 * stroke, height: box.height - 2 * stroke)
            let capInset = strokeInset(cap)
            if let room = PipelineRotation.inscribed(inner, angle: angle),
               let found = fit(in: CGRect(x: 0, y: 0, width: room.width + 2 * capInset, height: room.height + 2 * capInset)),
               !found.vertical, found.size <= current.size + 0.01, found.size >= current.size * rotationSizeRatio {
                let tilted = compact(found, text: active, box: CGRect(origin: .zero, size: room), stroke: 0,
                                     sourceHeight: block.bounds.height)
                let pad = 2 * strokeInset(tilted.size)
                let text = CGSize(width: tilted.extent.width + pad, height: tilted.extent.height + pad)
                let outer = PipelineRotation.bounds(CGRect(origin: .zero, size: text), angle: angle)
                let shell = Fit(size: tilted.size, lines: tilted.lines, extent: outer.size, vertical: false)
                let rotatedBounds = frameFor(shell, in: box, stroke: 0, page: page, anchor: anchor)
                if !intersectsAny(rotatedBounds, placedFrames), page.contains(rotatedBounds.insetBy(dx: 0.5, dy: 0.5)) {
                    placed = PipelinePlacedText(blockID: block.id,
                                          frame: CGRect(x: rotatedBounds.midX - text.width / 2,
                                                        y: rotatedBounds.midY - text.height / 2,
                                                        width: text.width, height: text.height),
                                          fontPixels: tilted.size, vertical: false, lines: tilted.lines, angle: angle)
                }
            }
        }
        return placed
    }

    /// Largest remaining strip of `box` beside each intersecting frame; a covered box moves beside it.
    static func carve(_ box: CGRect, around frames: [CGRect], page: CGRect) -> CGRect {
        var result = box
        for frame in frames {
            let overlap = result.intersection(frame)
            guard !overlap.isNull, overlap.width > 0.5, overlap.height > 0.5 else { continue }
            // Raw extents: CGRect.width/height standardize negative strips.
            let strips: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
                (result.minX, result.minY, frame.minX - result.minX, result.height),
                (frame.maxX, result.minY, result.maxX - frame.maxX, result.height),
                (result.minX, result.minY, result.width, frame.minY - result.minY),
                (result.minX, frame.maxY, result.width, result.maxY - frame.maxY)
            ]
            let candidates = strips.filter { $0.2 > 0 && $0.3 > 0 }.map { CGRect(x: $0.0, y: $0.1, width: $0.2, height: $0.3) }
            if let best = candidates.max(by: { $0.width * $0.height < $1.width * $1.height }) {
                result = best
                continue
            }
            let size = result.size
            let beside = [
                CGRect(x: frame.maxX, y: result.minY, width: size.width, height: size.height),
                CGRect(x: frame.minX - size.width, y: result.minY, width: size.width, height: size.height),
                CGRect(x: result.minX, y: frame.maxY, width: size.width, height: size.height),
                CGRect(x: result.minX, y: frame.minY - size.height, width: size.width, height: size.height)
            ].map { clamp($0, page: page) }.filter { !intersectsAny($0, frames) }
            func distance(_ rect: CGRect) -> CGFloat { hypot(rect.midX - box.midX, rect.midY - box.midY) }
            if let nearest = beside.min(by: { distance($0) < distance($1) }) { result = nearest }
        }
        return result
    }

    private static func intersectsAny(_ rect: CGRect, _ others: [CGRect]) -> Bool {
        others.contains { other in
            let overlap = rect.intersection(other)
            return !overlap.isNull && overlap.width > 0.5 && overlap.height > 0.5
        }
    }

    /// Text frame (with stroke) centred on `anchor` (default: box centre), kept in the box and page.
    static func frameFor(_ fit: Fit, in box: CGRect, stroke: CGFloat, page: CGRect, anchor: CGPoint? = nil) -> CGRect {
        let size = CGSize(width: fit.extent.width + 2 * stroke, height: fit.extent.height + 2 * stroke)
        let centre = anchor ?? CGPoint(x: box.midX, y: box.midY)
        func axis(_ centre: CGFloat, _ length: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
            let start = centre - length / 2
            guard length <= high - low else { return (low + high - length) / 2 }
            return min(max(start, low), high - length)
        }
        let margin = min(12, max(2, (fit.size * 0.12).rounded(.up)))
        let inner = page.insetBy(dx: margin, dy: margin)
        let edge = inner.width >= size.width && inner.height >= size.height ? inner : page
        return clamp(CGRect(x: axis(centre.x, size.width, box.minX, box.maxX),
                            y: axis(centre.y, size.height, box.minY, box.maxY),
                            width: size.width, height: size.height), page: edge)
    }

    /// Horizontal fit at `size` whose lines may be as wide as the row spans at their height, centred
    /// on `centreY`; nil when no line count fits (or a word would split and `whole`).
    static func spanFit(_ text: MeasuredText, size: CGFloat, rows: PipelineRowSpans, centreY: CGFloat, stroke: CGFloat,
                        whole: Bool) -> (fit: Fit, top: CGFloat)? {
        let pitch = size * lineHeightEm, ink = size * inkHeightEm, scale = size / referenceSize
        let most = Int((rows.bottom - rows.top - 2 * stroke - ink) / pitch) + 1
        guard most >= 1, scale > 0 else { return nil }
        for count in 1...min(most, 40) {
            let height = CGFloat(count - 1) * pitch + ink
            let top = min(max(centreY - height / 2, rows.top + stroke), rows.bottom - stroke - height)
            let halves = (0..<count).map { line in
                rows.halfWidth(top + CGFloat(line) * pitch - stroke, top + CGFloat(line) * pitch + ink + stroke) - stroke
            }
            let wrapped = text.wrap(limits: { line in line < count ? max(0, 2 * halves[line] * widthSlack / scale) : 0 })
            guard wrapped.lines.count == count, !(whole && wrapped.split),
                  zip(wrapped.widths, halves).allSatisfy({ $0 * scale <= 2 * $1 + 0.01 }) else { continue }
            return (Fit(size: size, lines: wrapped.lines, extent: CGSize(width: wrapped.widest * scale, height: height),
                        vertical: false), top)
        }
        return nil
    }

    /// The narrowest same-size wrap no taller than the source (or the fit) that fits the box, so a
    /// grown box does not spread the text into long lines. In a balloon (`wide`) the lines keep the
    /// balloon's width: only wraps within `compactBreakWidth` of the full-width one compete, on bad breaks
    /// (page 0028: eight words in 7 lines of 59 px inside a 120 px balloon).
    static func compact(_ fit: Fit, text: MeasuredText, box: CGRect, stroke: CGFloat, sourceHeight: CGFloat,
                        wide: Bool = false) -> Fit {
        guard !fit.vertical, fit.lines.count >= 2 else { return fit }
        let scale = fit.size / referenceSize
        let maxHeight = min(box.height - 2 * stroke, max(sourceHeight, fit.extent.height))
        if wide {
            var wraps = [fit]
            while wraps.count < 8, let last = wraps.last {
                let width = last.extent.width / widthSlack - 0.05
                guard width >= fit.extent.width / compactBreakWidth, width >= text.widestWord * scale / widthSlack else { break }
                let next = horizontalFit(text, size: fit.size, width: width)
                guard next.extent.height <= box.height - 2 * stroke + 0.01 else { break }
                wraps.append(next)
            }
            return wraps.min { (badBreaks($0.lines), $0.lines.count) < (badBreaks($1.lines), $1.lines.count) } ?? fit
        }
        let whole = text.widestWord * scale / widthSlack
        // The narrowest wrap wins unless one at most 1.15x wider has fewer bad breaks.
        var wraps = [fit]
        while wraps.count < 64, let last = wraps.last {
            let width = last.extent.width / widthSlack - 0.05
            guard width >= whole else { break }
            let next = horizontalFit(text, size: fit.size, width: width)
            guard next.extent.height <= maxHeight + 0.01 else { break }
            wraps.append(next)
        }
        let narrowest = wraps[wraps.count - 1], limit = narrowest.extent.width * compactBreakWidth + 0.01
        return wraps.reversed().filter { $0.extent.width <= limit }
            .min { badBreaks($0.lines) < badBreaks($1.lines) } ?? narrowest
    }

    /// Lines of one bare grapheme plus breaks that split a Korean phrase.
    static func badBreaks(_ lines: [String]) -> Int {
        guard lines.count > 1 else { return 0 }
        return lines.filter { $0.count == 1 && $0.allSatisfy(\.isLetter) }.count + zip(lines, lines.dropFirst()).filter { a, b in
            guard let last = a.split(separator: " ").last, let first = b.split(separator: " ").first else { return false }
            return MeasuredText.couples(String(last), String(first))
        }.count
    }

    private static func alignedFrames(_ fit: Fit, in box: CGRect, stroke: CGFloat, page: CGRect) -> [CGRect] {
        let centred = frameFor(fit, in: box, stroke: stroke, page: page)
        let width = centred.width, height = centred.height
        let candidates = [
            centred,
            CGRect(x: centred.minX, y: box.minY, width: width, height: height),
            CGRect(x: centred.minX, y: box.maxY - height, width: width, height: height),
            CGRect(x: box.minX, y: centred.minY, width: width, height: height),
            CGRect(x: box.maxX - width, y: centred.minY, width: width, height: height)
        ]
        return candidates.map { clamp($0, page: page) }
    }

    static func clamp(_ rect: CGRect, page: CGRect) -> CGRect {
        let width = min(rect.width, page.width), height = min(rect.height, page.height)
        let x = min(max(rect.minX, page.minX), page.maxX - width)
        let y = min(max(rect.minY, page.minY), page.maxY - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

/// Last S9 pass: painted lines stay inside their own detected balloon (the S4b box, or its row spans) and out of
/// every other block's balloon. A frame that breaks this is re-set at the same size (row spans, then the box),
/// else moved (text outside balloons), else shrunk step by step down to `confineFloor` x its size.
extension PipelineLayout {
    static let confineFloor: CGFloat = 0.6, confineStep: CGFloat = 0.95

    struct BalloonShape {
        let box: CGRect
        let rows: PipelineRowSpans?

        func contains(_ rect: CGRect) -> Bool {
            if box.insetBy(dx: -0.5, dy: -0.5).contains(rect) { return true }
            guard let rows else { return false }
            let half = rows.halfWidth(rect.minY, rect.maxY)
            return half > 0 && max(rows.centre - rect.minX, rect.maxX - rows.centre) <= half + 0.5
        }

        func touches(_ rect: CGRect) -> Bool {
            let overlap = rect.intersection(box)
            if !overlap.isNull, overlap.width > 0.5, overlap.height > 0.5 { return true }
            guard let rows, rows.step > 0 else { return false }
            let first = max(0, Int(((rect.minY - rows.top) / rows.step).rounded(.down)))
            let last = min(rows.halfWidths.count - 1, Int(((rect.maxY - rows.top) / rows.step).rounded(.up)) - 1)
            guard first <= last else { return false }
            for i in first...last where rows.halfWidths[i] > 0 {
                if min(rect.maxX, rows.centre + rows.halfWidths[i]) - max(rect.minX, rows.centre - rows.halfWidths[i]) > 0.5 { return true }
            }
            return false
        }
    }

    static func shape(_ block: PipelineBlock) -> BalloonShape? {
        block.detectedBalloon.map { BalloonShape(box: $0, rows: block.rows) }
    }

    /// The painted area of each line (horizontal) or the whole frame (vertical), stroke included, as the painter sets it.
    static func paintedLines(_ item: PipelinePlacedText, _ block: PipelineBlock) -> [CGRect] {
        guard !item.vertical, !item.lines.isEmpty else { return [item.frame] }
        let size = item.fontPixels, stroke = strokeWidth(for: block, fontPixels: size)
        let leading = item.leading ?? (block.role == .narration)
        let font = font(size: size, bold: isBold(block))
        return item.lines.enumerated().map { index, text in
            let attributed = NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
            let width = CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(attributed), nil, nil, nil))
            let top = item.frame.minY + stroke + CGFloat(index) * size * lineHeightEm
            let x = leading ? item.frame.minX + stroke : item.frame.midX - width / 2
            return CGRect(x: x - stroke, y: top - stroke, width: width + 2 * stroke, height: size * inkHeightEm + 2 * stroke)
        }
    }

    static func confine(_ placed: inout [PipelinePlacedText], _ blocks: [PipelineBlock], texts: [MeasuredText], page: CGRect) {
        let shapes = blocks.map(shape)
        for index in placed.indices where placed[index].angle == nil {
            let block = blocks[index], own = shapes[index]
            // A balloon holding 30% or more of this block's source ink is shared (a sibling the gate caught), not foreign.
            let lineArea = block.lines.reduce(CGFloat(0)) { $0 + $1.bounds.width * $1.bounds.height }
            func shares(_ box: CGRect) -> Bool {
                let inside = block.lines.reduce(CGFloat(0)) { sum, line in
                    let overlap = line.bounds.intersection(box)
                    return sum + (overlap.isNull ? 0 : overlap.width * overlap.height)
                }
                return lineArea > 0 && inside >= 0.3 * lineArea
            }
            let others = shapes.indices.compactMap { other -> BalloonShape? in
                guard other != index, let shape = shapes[other], shape.box != block.detectedBalloon, !shares(shape.box) else { return nil }
                return shape
            }
            func holds(_ item: PipelinePlacedText) -> Bool {
                let lines = paintedLines(item, block)
                if let own, !lines.allSatisfy(own.contains) { return false }
                return !lines.contains { line in others.contains { $0.touches(line) } }
            }
            let current = placed[index]
            guard !holds(current) else { continue }
            let frames = placed.indices.filter { $0 != index }.map { placed[$0].bounds }
            func accepted(_ item: PipelinePlacedText) -> Bool {
                page.contains(item.frame.insetBy(dx: 0.5, dy: 0.5)) && !intersectsAny(item.frame, frames) && holds(item)
                    && (!loneLetter(item) || loneLetter(current))
            }
            func item(_ fit: Fit, _ frame: CGRect) -> PipelinePlacedText {
                PipelinePlacedText(blockID: current.blockID, frame: frame, fontPixels: fit.size, vertical: fit.vertical,
                                   lines: fit.lines, angle: nil, leading: current.leading)
            }
            func options(_ size: CGFloat) -> [PipelinePlacedText] {
                let text = texts[index], stroke = strokeWidth(for: block, fontPixels: size)
                var result: [PipelinePlacedText] = []
                if let own {
                    let centre = CGPoint(x: own.box.midX, y: own.box.midY)
                    if !current.vertical, let rows = own.rows {
                        for whole in [true, false] {
                            if let found = spanFit(text, size: size, rows: rows, centreY: centre.y, stroke: stroke, whole: whole) {
                                result.append(item(found.fit, CGRect(x: rows.centre - found.fit.extent.width / 2 - stroke, y: found.top - stroke,
                                                                     width: found.fit.extent.width + 2 * stroke,
                                                                     height: found.fit.extent.height + 2 * stroke)))
                            }
                        }
                    }
                    let inner = own.box.insetBy(dx: stroke, dy: stroke)
                    // The orientation never changes here.
                    let fit = current.vertical ? verticalFit(text, size: size, height: inner.height) : horizontalFit(text, size: size, width: inner.width)
                    if fit.extent.width <= inner.width + 0.01 && fit.extent.height <= inner.height + 0.01 {
                        let kept = compact(fit, text: text, box: own.box, stroke: stroke, sourceHeight: block.bounds.height, wide: true)
                        result.append(item(kept, frameFor(kept, in: own.box, stroke: stroke, page: page, anchor: centre)))
                    }
                    return result
                }
                // Outside a balloon: the same wrap scaled, about the current centre, then nudged away in 1/4 em steps.
                let ratio = size / current.fontPixels
                let fit = current.vertical
                    ? verticalFit(text, size: size, height: max(1, (current.frame.height - 2 * strokeWidth(for: block, fontPixels: current.fontPixels)) * ratio))
                    : horizontalFit(text, size: size, width: max(1, (current.frame.width - 2 * strokeWidth(for: block, fontPixels: current.fontPixels)) * ratio))
                let width = fit.extent.width + 2 * stroke, height = fit.extent.height + 2 * stroke
                let base = CGRect(x: current.frame.midX - width / 2, y: current.frame.midY - height / 2, width: width, height: height)
                result.append(item(fit, base))
                let step = size / 4
                for distance in 1...12 {
                    let d = CGFloat(distance) * step
                    for (dx, dy) in [(d, 0), (-d, 0), (0, d), (0, -d), (d, d), (-d, d), (d, -d), (-d, -d)] as [(CGFloat, CGFloat)] {
                        result.append(item(fit, base.offsetBy(dx: dx, dy: dy)))
                    }
                }
                return result
            }
            var size = current.fontPixels
            let lowest = max(floorPixels, current.fontPixels * confineFloor)
            while size >= lowest - 0.01 {
                // Among the settings that hold at this size, the fewest bad line breaks (then the first offered).
                if let found = options(size).filter(accepted).enumerated()
                    .min(by: { (badBreaks($0.element.lines), $0.offset) < (badBreaks($1.element.lines), $1.offset) })?.element {
                    placed[index] = found
                    break
                }
                let next = (size * confineStep * 4).rounded(.down) / 4
                guard next < size else { break }
                size = next
            }
        }
    }
}
