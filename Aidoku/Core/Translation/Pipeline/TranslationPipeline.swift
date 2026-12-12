import CoreGraphics
import Foundation

// Pipeline orchestrator for one page:
//   decode -> S1 layout || S2 detect -> S2b assemble -> S3 recognize -> S4 group + roles
//   -> S5 translate || (S8 style -> S6 mask -> S7 inpaint) -> S9 layout -> S10 paint
// S8/S6/S7 do not read translations, so they run during the LLM call (S8 on every S4 block,
// S6/S7 on the predicted paint set); S6/S7 are recomputed when S5 paints a different set,
// S8 when S5 changed a field it reads. A failed stage keeps the original pixels of the blocks
// it affects and is reported in `PipelinePageResult.failure`.

/// Fills `translation` (and may refine `role`): live `PipelineTranslation.translate` or a replay.
typealias PipelineTranslator = @Sendable (_ page: PipelinePage, _ blocks: [PipelineBlock]) async throws -> [PipelineBlock]

/// Admission hooks around the non-LLM compute phases; the defaults admit everything.
struct PipelineHooks: Sendable {
    /// S1-S4 are done; called once, before S5 and the overlapped back work start.
    var frontFinished: @Sendable () -> Void = {}
    /// Brackets each back compute phase: the overlapped S8/S6/S7 (during S5)
    /// and the post-S5 tail (S9/S10 plus any recompute). Never held across S5.
    var acquireBack: @Sendable () async throws -> Void = {}
    var releaseBack: @Sendable () -> Void = {}
    /// Ids S5 is expected to translate (S6/S7 speculate on them minus background
    /// blocks); nil predicts every non-background block.
    var predictTranslated: (@Sendable (_ blocks: [PipelineBlock]) -> Set<Int>)?
    /// S5's output when it is known ahead (replayed translations) for S5's input blocks: S6/S7 then
    /// speculate on exactly the blocks S10 paints.
    var predictOutput: (@Sendable (_ blocks: [PipelineBlock]) -> [PipelineBlock])?
    /// The page's current scheduling rank (lower first) for shared S3 recognizer handles and S7 inpainters.
    var recognitionRank: @Sendable () -> Int = { 0 }
    /// Whether the page is visible now: its tail skips the back slot when S5 changed nothing
    /// S6-S8 read (S9/S10 only, ~5 ms, on buffers it already holds).
    var isForeground: @Sendable () -> Bool = { false }
    /// Keeps the restored pixels of the erased regions in the result (the app's stored page).
    var capturesBackground = false
    /// Host-only stage checkpoints to reuse and record (nil in the app).
    var checkpoints: PipelineCheckpoints?
    /// Host-only: the result reports what S10 painted each block with (`PipelinePageResult.paints`).
    var capturesPaint = false
}

@available(iOS 18.0, macOS 15.0, *)
enum TranslationPipeline {
    /// Host-only observer of each page's S6 removal mask (page id, width, height, mask, erased block
    /// ids), for mask scoring when knobs are re-fitted; nil in the app. Set before any page runs.
    nonisolated(unsafe) static var removalObserver: (@Sendable (String, Int, Int, [UInt8], [Int]) -> Void)?
    /// Host-only observer of each page's S6 glyph probability before threshold and dilation (page id, width,
    /// height, 65535 = 1), for scoring every mask threshold from one run; nil in the app.
    nonisolated(unsafe) static var probabilityObserver: (@Sendable (String, Int, Int, [UInt16]) -> Void)?

    enum Stage {
        static let decode = "decode"
        static let layout = "s1_layout"
        static let detect = "s2_detect"
        static let assemble = "s2_assemble"
        static let parallel = "s1_s2_wall"
        static let recognize = "s3_recognize"
        /// S3refine: the line-box edge snap after the keep gate (PipelineLineBoxes).
        static let refine = "s3_refine"
        static let group = "s4_group"
        static let translate = "s5_translate"
        static let style = "s8_style"
        static let mask = "s6_mask"
        static let inpaint = "s7_inpaint"
        static let place = "s9_layout"
        static let paint = "s10_paint"
        /// Decode through S4 (everything before the LLM call).
        static let front = "front_wall"
        /// The overlapped S8/S6/S7 branch, including its admission wait.
        static let back = "back_overlap_wall"
        /// From the later of S5 and the back branch to the finished page.
        static let tail = "tail_wall"
        /// 1 when S5 painted a different block set than predicted (S6/S7 recomputed).
        static let speculationMiss = "speculation_miss"
        /// Full-page pixel conversions of the source image (decode included).
        static let conversions = "decode_conversions"
        static let total = "total"
        /// `total` minus S5: the non-LLM work on the page's critical path.
        static let nonLLM = "total_non_llm"
    }

    private struct Front: Sendable {
        var layout: [PipelineLayoutRegion] = []
        var lines: [PipelineLine] = []
        var raster: PipelinePageRaster?
        var frame: NativeOCRRGBAFrame?
        var gray: PipelineGrayRaster?
        /// S3 on the S2b lines (before the keep gate); nil when S3 did not run.
        var recognized: Result<[PipelineLine], Error>?
        var stages: [String: Double] = [:]
        var failures: [String] = []
    }

    /// Restored background for one paint set (S6 + S7).
    private struct Erased: Sendable {
        /// The restored page, whose bytes S10 takes and paints over in place (behind a reference so the
        /// async let result's copy does not share them).
        var restored: PipelineRasterHandoff?
        /// The restored page when no shared raster was decoded.
        var background: CGImage?
        /// The page regions S7 writes, when the result keeps their restored pixels, and their removed tiles.
        var regions: [CGRect]?
        var regionTiles: [[Bool]?]?
        /// The source pixels S7 overwrote in `restored` (speculation only): a miss gets the page back from them.
        var source: [PipelineBackgroundPatch]?
        /// The S6 mask and its paint set, kept for a checkpoint.
        var removal: [UInt8]?
        var paintable: [Int] = []
        var failure: String?
        var stages: [String: Double] = [:]
    }

    /// The overlapped back branch: S8 on the S4 blocks, then S6/S7 on the predicted paint set.
    private struct Back: Sendable {
        var styled: [PipelineBlock]?
        var paintable: [PipelineBlock] = []
        var erased: Erased?
        var failure: String?
        var stages: [String: Double] = [:]
    }

    /// What the back branch reads from S1 || S2. The raster lives in a reference, not an `async let`
    /// capture, which the optimized build borrowed and freed while S8 still read it (use-after-free).
    private final class BackInput: @unchecked Sendable {
        let layout: [PipelineLayoutRegion]
        private let lock = NSLock()
        private var raster: PipelinePageRaster?
        init(layout: [PipelineLayoutRegion], raster: PipelinePageRaster?) {
            self.layout = layout
            self.raster = raster
        }
        /// Hands the raster to the caller (the back branch), which then frees it when it ends.
        func takeRaster() -> PipelinePageRaster? { lock.withLock { defer { raster = nil }; return raster } }
    }

    /// Raised when S5 throws: its blocks then paint nothing, so the speculative S6/S7 is skipped.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false
        var isRaised: Bool { lock.withLock { raised } }
        func raise() { lock.withLock { raised = true } }
    }

    static func milliseconds(since start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    static func run(_ source: PipelinePage, models: PipelineModels, translate: PipelineTranslator,
                    hooks: PipelineHooks = PipelineHooks()) async -> PipelinePageResult {
        let started = DispatchTime.now().uptimeNanoseconds
        // Every stage uses the capped page; the reader shows the output aspect-fit, so a
        // smaller same-aspect bitmap displays the same.
        guard let page = cappedPage(source) else {
            return PipelinePageResult(pageID: source.id, blocks: [], placed: [], output: source.image,
                                timings: PipelineTimings(), failure: "decode: page exceeds the pixel cap and could not be downscaled")
        }
        var timings = PipelineTimings()
        var failures: [String] = []
        let pageSize = CGSize(width: page.width, height: page.height)

        // S1 || S2 (after one shared pixel decode), or a saved S1-S4b checkpoint (host only).
        let savedFront = hooks.checkpoints?.savedFront.flatMap { $0.blocks != nil || $0.recognized != nil ? $0 : nil }
        var front = Front()
        if let savedFront {
            let start = DispatchTime.now().uptimeNanoseconds
            front.raster = decodePixels(page.image).raster
            front.layout = savedFront.layout
            // S4/S4b rerun on the saved lines read the gray page.
            if savedFront.blocks == nil { front.gray = PipelineGrayRaster(image: page.image) }
            front.stages[Stage.decode] = milliseconds(since: start)
        } else {
            front = await runFront(page, models: models, rank: hooks.recognitionRank)
        }
        timings.stages.merge(front.stages) { $0 + $1 }
        failures += front.failures
        // A page cancelled during S1 || S2 (result discarded) skips S3/S4 and the rest.
        if Task.isCancelled {
            return PipelinePageResult(pageID: page.id, blocks: [], placed: [], output: page.image, timings: timings,
                                failure: (failures + ["cancelled"]).joined(separator: "; "))
        }
        let layout = front.layout
        let classified: [PipelineBlock]
        var read: [PipelineLine] = savedFront?.recognized ?? []
        // The S3 lines after the keep gate, before S3refine (a checkpoint field).
        var unrefined = savedFront?.unrefined
        if let saved = savedFront?.classified, savedFront?.blocks != nil {
            classified = saved
        } else {
            // An S4 rerun refines the saved pre-refine lines with the current model (older checkpoints without
            // them keep their saved lines).
            if savedFront != nil, let unrefined {
                let fragments = savedFront?.detected ?? [], gray = front.gray
                read = await timings.record(Stage.refine) {
                    PipelineLineBoxes.refine(unrefined, fragments: fragments, layout: layout, gray: gray, pageSize: pageSize)
                }
            } else if savedFront == nil {
                // S3 (run in runFront)
                do {
                    read = try front.recognized?.get() ?? []
                    read = PipelineLineKeep.filter(read, layout: layout, pageSize: pageSize)
                    let kept = read, fragments = front.lines, gray = front.gray
                    unrefined = kept
                    read = await timings.record(Stage.refine) {
                        PipelineLineBoxes.refine(kept, fragments: fragments, layout: layout, gray: gray, pageSize: pageSize)
                    }
                } catch { failures.append("s3: \(error)") }
            }
            // S4
            let grouped = await timings.record(Stage.group) {
                let grouped = PipelineGrouping.group(read, layout: layout, pageSize: pageSize, raster: front.gray,
                                               direction: page.readingDirection)
                return PipelineGrouping.mergeColumns(PipelineRoleFilter.classify(grouped, layout: layout), raster: front.gray,
                                                     pageSize: pageSize, layout: layout, direction: page.readingDirection)
            }
            if let frame = front.frame {
                let lines = read
                classified = await timings.record(Stage.group) {
                    await PipelineGrouping.rereadRuby(grouped, lines: lines, frame: frame, engine: models.recognition,
                                                      rank: hooks.recognitionRank)
                }
            } else {
                classified = grouped
            }
        }
        // S5 (LLM or replay) reads only the S4 text, bounds and roles: it starts before S4b, whose
        // fields are put back on its result below.
        async let translated: (result: Result<[PipelineBlock], Error>, ms: Double) = {
            let start = DispatchTime.now().uptimeNanoseconds
            do { return (.success(try await translate(page, classified)), milliseconds(since: start)) } catch {
                return (.failure(error), milliseconds(since: start))
            }
        }()
        var blocks: [PipelineBlock]
        if let saved = savedFront?.blocks {
            blocks = saved
        } else {
            let gray = front.gray
            blocks = await timings.record(Stage.group) {
                PipelineInterior.apply(classified, raster: gray, pageSize: pageSize, layout: layout)
            }
            if failures.isEmpty {
                hooks.checkpoints?.record(front: .init(layout: layout, recognized: read, classified: classified, blocks: blocks,
                                                       detected: savedFront?.detected ?? front.lines, unrefined: unrefined))
            }
        }
        timings.stages[Stage.front] = milliseconds(since: started)
        hooks.frontFinished()
        // Only S2-S4 read the frame and gray raster; free them before the provider wait.
        front.frame = nil
        front.gray = nil

        // S5 (LLM or replay) || S8 -> S6 -> S7 (S6/S7 on the predicted paint set).
        let candidates = blocks
        let predicted = hooks.predictTranslated?(candidates)
        // The paint set S6/S7 speculate on: that of S5's known output (a replay), else of every predicted block
        // translated with its S4 role, through the same speech rescue, art guard and paint rules as S5's result.
        let expected = hooks.predictOutput?(classified) ?? classified.map { block in
            guard block.role != .background, predicted?.contains(block.id) ?? true else { return block }
            var block = block
            block.translation = block.sourceText
            // Short text S1 hardly sees as text (under the lettering bar) is mostly an sfx S5 keeps as drawn.
            var sound = block
            sound.role = .sfx
            if PipelineRoleFilter.keepsSource(sound),
               PipelineRoleFilter.evidence(.text, block.bounds, layout) < PipelineRoleFilter.letteringText { block = sound }
            return block
        }
        let likely = Set(settled(expected, interior: candidates, layout: layout).filter(PipelineLayout.isPaintable).map(\.id))
        let translateFailed = Flag()
        // Only the back branch reads the page raster: it is freed when that ends, not held across
        // the provider wait; a speculation miss gets the same bytes back from S7's result.
        let backInput = BackInput(layout: front.layout, raster: front.raster)
        front.raster = nil
        async let overlapped = runBack(page, blocks: candidates, predicted: likely, input: backInput, models: models,
                                       hooks: hooks, stop: translateFailed)
        let (translation, translateMilliseconds) = await translated
        switch translation {
        case .success(let output):
            blocks = settled(output, interior: candidates, layout: layout)
        case .failure(let error):
            translateFailed.raise()
            failures.append("s5: \(error)")
        }
        timings.stages[Stage.translate] = translateMilliseconds
        var back = await overlapped
        withExtendedLifetime(backInput) {}
        timings.stages.merge(back.stages) { $0 + $1 }
        if let failure = back.failure { failures.append(failure) }

        let tailStart = DispatchTime.now().uptimeNanoseconds
        var admitted = false
        // S8 and S6/S7 results stay valid when S5 changed nothing they read (style is read by neither check).
        let styleReused = back.styled.map { styled in
            styled.count == blocks.count && zip(styled, blocks).allSatisfy { styleInput($0) == styleInput($1) }
        } ?? false
        let paintableBlocks = blocks.filter(PipelineLayout.isPaintable)
        // S6 spares the other S4 blocks' lines either way, so the paint set alone decides a hit.
        let speculationHit = back.erased != nil && back.paintable.map(eraseInput) == paintableBlocks.map(eraseInput)
        // Nothing to erase or paint (no text, or S5 failed), or a visible page whose S6-S8 results
        // all stand: the cheap rest needs no back slot, so it never queues behind another page's S6/S7.
        if !paintableBlocks.isEmpty, !(styleReused && speculationHit && hooks.isForeground()) {
            do {
                try await hooks.acquireBack()
                admitted = true
            } catch { failures.append("back: \(error)") }
        }
        // A cancelled page (result discarded) skips the tail, which could run unadmitted.
        if Task.isCancelled {
            if admitted { hooks.releaseBack() }
            failures.append("cancelled")
            timings.stages[Stage.tail] = milliseconds(since: tailStart)
            return PipelinePageResult(pageID: page.id, blocks: blocks, placed: [], output: page.image,
                                timings: timings, failure: failures.joined(separator: "; "))
        }

        // S8 result: reused when S5 changed nothing S8 reads.
        if styleReused, let styled = back.styled {
            blocks = zip(blocks, styled).map { block, measured in
                var block = block
                block.style = measured.style
                return block
            }
        } else {
            let unstyled = blocks
            blocks = await timings.record(Stage.style) { PipelineStyle.estimate(page, blocks: unstyled) }
        }

        // (S6 -> S7, only when the prediction missed) || S9
        let paintable = blocks.filter(PipelineLayout.isPaintable)
        let finalBlocks = blocks
        async let placement: (placed: [PipelinePlacedText], ms: Double) = {
            let start = DispatchTime.now().uptimeNanoseconds
            let placed = paintable.isEmpty ? [] : PipelineLayout.place(paintable, pageSize: pageSize, image: page.image)
            return (placed, milliseconds(since: start))
        }()
        var erased: Erased?
        if !paintable.isEmpty {
            if speculationHit, let speculative = back.erased {
                erased = speculative
            } else {
                timings.stages[Stage.speculationMiss] = 1
                // The page bytes again: the speculative restore with its source pixels written back (no
                // second decode), and the stale background and mask freed before recomputing them.
                var source = back.erased?.source == nil ? nil : back.erased?.restored?.take()
                if let patches = back.erased?.source, source != nil {
                    PipelineBackgroundPatch.write(patches, into: &source!.rgba, width: page.width)
                }
                back.erased = nil
                let recomputed = await erase(page, paintable: paintable, kept: unerased(candidates, paintable),
                                             layout: layout,
                                             raster: (source ?? decodePixels(page.image).raster).map(PipelineRasterHandoff.init), models: models,
                                             rank: hooks.recognitionRank, capturesBackground: hooks.capturesBackground, checkpoints: hooks.checkpoints)
                timings.stages.merge(recomputed.stages) { $0 + $1 }
                erased = recomputed
            }
            if let failure = erased?.failure { failures.append(failure) }
        }
        let (placed, placeMilliseconds) = await placement
        timings.stages[Stage.place, default: 0] += placeMilliseconds

        // S10. Without a restored background the source pixels stay untouched.
        var output = page.image
        var painted: [PipelinePlacedText] = []
        var restored: CGImage?
        var background: [PipelineBackgroundPatch]?
        var paints: [PipelinePaintRecord]?
        if var pixels = erased?.restored?.take()?.rgba {
            background = erased?.regions.map {
                PipelineBackgroundPatch.capture($0, from: pixels, width: page.width, tiles: erased?.regionTiles)
            }
            if let checkpoints = hooks.checkpoints, let erased, let removal = erased.removal {
                let regions = erased.regions ?? PipelineBackgroundPatch.regions(removal: removal, width: page.width, height: page.height)
                checkpoints.record(erase: .init(paintable: erased.paintable, removal: removal,
                                                restored: PipelineBackgroundPatch.capture(regions, from: pixels, width: page.width)))
            }
            if hooks.capturesPaint {
                paints = PipelinePainter.records(pixels: &pixels, width: page.width, height: page.height, blocks: finalBlocks, placed: placed)
            }
            // The only reference to the restored bytes: S10 paints over them in place, no page copy.
            restored = await timings.record(Stage.paint) {
                PipelinePainter.paint(pixels: &pixels, width: page.width, height: page.height, blocks: finalBlocks, placed: placed)
            }
        } else if let background = erased?.background {
            restored = await timings.record(Stage.paint) { PipelinePainter.paint(background: background, blocks: finalBlocks, placed: placed) }
        }
        if let restored {
            painted = placed
            output = restored
            let placedIDs = Set(placed.map(\.blockID))
            let unplaced = paintable.filter { !placedIDs.contains($0.id) }.count
            if unplaced > 0 { failures.append("s9: \(unplaced) erased block(s) not placed") }
        }
        if admitted { hooks.releaseBack() }
        timings.stages[Stage.tail] = milliseconds(since: tailStart)
        let total = milliseconds(since: started)
        timings.stages[Stage.total] = total
        timings.stages[Stage.nonLLM] = total - translateMilliseconds
        return PipelinePageResult(pageID: page.id, blocks: finalBlocks, placed: painted, output: output,
                            timings: timings,
                            failure: failures.isEmpty ? nil : failures.joined(separator: "; "),
                            background: restored == nil ? nil : background, paints: restored == nil ? nil : paints)
    }

    /// The same page within `maxPixels`, else downscaled with its aspect kept; nil when
    /// the smaller raster cannot be allocated.
    static func cappedPage(_ page: PipelinePage, maxPixels: Int = ImagePixelCap.maxPixels) -> PipelinePage? {
        guard ImagePixelCap.exceeds(width: page.width, height: page.height, maxPixels: maxPixels) else { return page }
        guard let image = ImagePixelCap.downscaled(page.image, maxPixels: maxPixels) else { return nil }
        return PipelinePage(id: page.id, image: image, readingDirection: page.readingDirection)
    }

    /// S5's blocks as S9/S10 read them: the speech rescue, S4b's fields put back from `interior`, the art guard.
    static func settled(_ output: [PipelineBlock], interior: [PipelineBlock], layout: [PipelineLayoutRegion]) -> [PipelineBlock] {
        let interior = Dictionary(interior.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let blocks = PipelineRoleFilter.rescuingSpeech(output, layout: layout).map { block in
            guard let source = interior[block.id] else { return block }
            var block = block
            block.balloon = source.balloon
            block.detectedBalloon = source.detectedBalloon
            block.rows = source.rows
            block.ground = source.ground
            block.panel = source.panel
            return block
        }
        return PipelineRoleFilter.keepingArt(blocks, layout: layout)
    }

    /// The non-background blocks of `blocks` left out of `erased`: S6 spares their lines.
    static func unerased(_ blocks: [PipelineBlock], _ erased: [PipelineBlock]) -> [PipelineBlock] {
        let ids = Set(erased.map(\.id))
        return blocks.filter { $0.role != .background && !ids.contains($0.id) }
    }

    /// The block fields S8 reads: everything except S5's translation/role and S8's own output.
    static func styleInput(_ block: PipelineBlock) -> PipelineBlock {
        var block = block
        block.translation = nil
        block.role = .dialogue
        block.style = nil
        return block
    }

    /// The block fields S6/S7 read for a paintable (non-background) block: all but the translation,
    /// S8's style and the dialogue/sfx distinction.
    static func eraseInput(_ block: PipelineBlock) -> PipelineBlock {
        var block = block
        block.translation = nil
        block.style = nil
        if block.role != .background { block.role = .dialogue }
        return block
    }

    private static func runBack(_ page: PipelinePage, blocks: [PipelineBlock], predicted: Set<Int>?, input: BackInput,
                                models: PipelineModels, hooks: PipelineHooks, stop: Flag) async -> Back {
        let start = DispatchTime.now().uptimeNanoseconds
        // Owned here from now on: S8's reference is dropped when it ends, the handoff's by S7.
        var raster = input.takeRaster()
        let handoff = raster.map(PipelineRasterHandoff.init)
        let layout = input.layout
        var back = Back()
        // A page without text has nothing to measure or erase: no back slot wait.
        if blocks.isEmpty {
            back.styled = []
            back.stages[Stage.back] = milliseconds(since: start)
            return back
        }
        // Not admitted (the tail then recomputes everything after S5) or cancelled.
        let admitted = (try? await hooks.acquireBack()) != nil
        guard admitted, !Task.isCancelled else {
            if admitted { hooks.releaseBack() }
            back.stages[Stage.back] = milliseconds(since: start)
            return back
        }
        var timings = PipelineTimings()
        // S6/S7 do not read S8's style, so S8 runs alongside them instead of before.
        let paintable = blocks.filter { $0.role != .background && (predicted?.contains($0.id) ?? true) }
        back.paintable = paintable
        // Skipped when the page was cancelled or S5 already failed (the result would be discarded).
        async let erased: Erased? = paintable.isEmpty || Task.isCancelled || stop.isRaised ? nil
            : erase(page, paintable: paintable, kept: unerased(blocks, paintable),
                    layout: layout, raster: handoff, models: models, rank: hooks.recognitionRank,
                    capturesBackground: hooks.capturesBackground, keepsSource: true, checkpoints: hooks.checkpoints)
        back.styled = await timings.record(Stage.style) { PipelineStyle.estimate(page, blocks: blocks, raster: raster) }
        // S7 then restores into the page bytes instead of a copy.
        raster = nil
        back.erased = await erased
        withExtendedLifetime(handoff) {}
        hooks.releaseBack()
        back.stages = timings.stages
        if let erased = back.erased { back.stages.merge(erased.stages) { $0 + $1 } }
        back.stages[Stage.back] = milliseconds(since: start)
        return back
    }

    private static func erase(_ page: PipelinePage, paintable: [PipelineBlock], kept: [PipelineBlock], layout: [PipelineLayoutRegion],
                              raster: PipelineRasterHandoff?, models: PipelineModels, rank: @escaping @Sendable () -> Int,
                              capturesBackground: Bool, keepsSource: Bool = false,
                              checkpoints: PipelineCheckpoints? = nil) async -> Erased {
        var timings = PipelineTimings()
        var erased = Erased()
        let saved = checkpoints?.savedErase(for: paintable)
        erased.paintable = paintable.map(\.id)
        var removal = await timings.record(Stage.mask) {
            if let saved { return saved.removal }
            let probability = probabilityObserver.map { observer in
                { (values: [UInt16]) in observer(page.id, page.width, page.height, values) }
            }
            // The shared raster holds exactly the bytes PipelineRemovalMask would convert itself.
            if let raster = raster?.current {
                return PipelineRemovalMask.build(rgba: raster.rgba, width: raster.width, height: raster.height,
                                           blocks: paintable, layout: layout, net: models.removalMask, probability: probability)
            }
            return PipelineRemovalMask.build(page, blocks: paintable, layout: layout, net: models.removalMask,
                                             probability: probability)
        }
        PipelineRemovalMask.spare(&removal, width: page.width, height: page.height, kept: kept, erased: paintable)
        removalObserver?(page.id, page.width, page.height, removal, paintable.map(\.id))
        if checkpoints != nil { erased.removal = removal }
        let regions = capturesBackground || keepsSource
            ? PipelineBackgroundPatch.regions(removal: removal, width: page.width, height: page.height) : nil
        if capturesBackground {
            erased.regions = regions
            erased.regionTiles = regions?.map { PipelineBackgroundPatch.tiles($0, removal: removal, width: page.width) }
        }
        if keepsSource, let regions, let current = raster?.current {
            erased.source = PipelineBackgroundPatch.capture(regions, from: current.rgba, width: page.width)
        }
        do {
            (erased.restored, erased.background) = try await timings.record(Stage.inpaint) {
                () async throws -> (PipelineRasterHandoff?, CGImage?) in
                guard removal.count == page.width * page.height else { throw PipelineFailure.maskSize }
                // A saved S7 result: the shared raster with the restored regions written back (host only).
                if let restored = saved?.restored, let raster, var pixels = raster.take()?.rgba {
                    PipelineBackgroundPatch.write(restored, into: &pixels, width: page.width)
                    return (PipelineRasterHandoff(PipelinePageRaster(width: page.width, height: page.height, rgba: pixels)), nil)
                }
                if let raster {
                    let pixels = try await PipelineInpaint.restorePixels(raster, mask: removal, models: models, rank: rank)
                    return (PipelineRasterHandoff(PipelinePageRaster(width: page.width, height: page.height, rgba: pixels)), nil)
                }
                return (nil, try await PipelineInpaint.restore(page, mask: removal, models: models))
            }
        } catch { erased.failure = "s7: \(error)" }
        erased.stages = timings.stages
        return erased
    }

    /// Decode -> S1 || S2 -> S2b -> S3. S3 starts on the S2 fragments while S1 still runs: a line S2b leaves
    /// unjoined keeps its fragment's polygon, and a read depends only on the polygon and the frame, so after
    /// S2b only the joined lines are left to read.
    private static func runFront(_ page: PipelinePage, models: PipelineModels,
                                 rank: @escaping @Sendable () -> Int) async -> Front {
        var front = Front()
        let started = DispatchTime.now().uptimeNanoseconds
        let pixels = decodePixels(page.image)
        front.stages[Stage.decode] = milliseconds(since: started)
        // Started after the decode: a lazily decoded page then reuses ImageIO's decoded pixels instead of
        // parking a pool thread on the decode lock (same bytes either way).
        async let gray: PipelineGrayRaster? = PipelineGrayRaster(image: page.image)
        front.stages[Stage.conversions] = Double(pixels.conversions)
        // One RGBA frame feeds both the detector and the recognizer (S3 reuses it).
        let frame = pixels.frame, raster = pixels.raster
        async let laid: (layout: [PipelineLayoutRegion], failure: String?, ms: Double?) = {
            guard let raster else { return ([], "decode: page raster unavailable", nil) }
            let start = DispatchTime.now().uptimeNanoseconds
            do { return (try await PipelineLayoutDetection.detect(raster, models: models), nil, milliseconds(since: start)) }
            catch { return ([], "s1: \(error)", milliseconds(since: start)) }
        }()
        var detectFailure: String?
        let detectStart = DispatchTime.now().uptimeNanoseconds
        do {
            front.lines = if let frame {
                try await PipelineDetection.detect(frame: frame, models: models)
            } else {
                try await PipelineDetection.detect(page, models: models)
            }
        } catch { detectFailure = "s2: \(error)" }
        front.stages[Stage.detect] = milliseconds(since: detectStart)
        let fragments = front.lines
        async let speculated: Result<[PipelineLine], Error>? = {
            guard let frame, !fragments.isEmpty else { return nil }
            do {
                return .success(try await PipelineRecognition.recognize(frame: frame, lines: fragments,
                                                                        engine: models.recognition, rank: rank))
            } catch { return .failure(error) }
        }()
        let s1 = await laid
        front.raster = raster
        front.layout = s1.layout
        if let ms = s1.ms { front.stages[Stage.layout] = ms }
        if let failure = s1.failure { front.failures.append(failure) }
        if let detectFailure { front.failures.append(detectFailure) }
        front.stages[Stage.parallel] = milliseconds(since: started)

        let assembleStart = DispatchTime.now().uptimeNanoseconds
        let assembled = PipelineLineAssembly.assemble(fragments, layout: front.layout)
        front.stages[Stage.assemble] = milliseconds(since: assembleStart)
        let recognizeStart = DispatchTime.now().uptimeNanoseconds
        let known = frame == nil || fragments.isEmpty ? [] : Set(fragments.map(\.polygon).map(polygonKey))
        let rest = assembled.filter { !known.contains(polygonKey($0.polygon)) }
        func read(_ lines: [PipelineLine]) async throws -> [PipelineLine] {
            guard !lines.isEmpty else { return [] }
            if let frame {
                return try await PipelineRecognition.recognize(frame: frame, lines: lines, engine: models.recognition, rank: rank)
            }
            return try await PipelineRecognition.recognize(page, lines: lines, engine: models.recognition, rank: rank)
        }
        async let restRead: Result<[PipelineLine], Error> = {
            do { return .success(try await read(rest)) } catch { return .failure(error) }
        }()
        let speculation = await speculated
        let restResult = await restRead
        do {
            var reads = try restResult.get()
            switch speculation {
            case .success(let lines)?: reads += lines
            case .failure?: reads += try await read(assembled.filter { known.contains(polygonKey($0.polygon)) })
            case nil: break
            }
            let byPolygon = Dictionary(reads.map { (polygonKey($0.polygon), ($0.text, $0.confidence)) },
                                       uniquingKeysWith: { first, _ in first })
            front.recognized = .success(assembled.compactMap { line in
                guard let hit = byPolygon[polygonKey(line.polygon)] else { return nil }
                var output = line
                output.text = hit.0
                output.confidence = hit.1
                return output
            })
        } catch { front.recognized = .failure(error) }
        front.stages[Stage.recognize] = milliseconds(since: recognizeStart)
        front.frame = frame
        front.gray = await gray
        return front
    }

    /// A line's polygon as a dictionary key (S3 reads a line from its polygon alone).
    private static func polygonKey(_ polygon: [CGPoint]) -> [CGFloat] { polygon.flatMap { [$0.x, $0.y] } }

    // MARK: - Shared page pixels

    /// Decodes the page once: for an opaque sRGB or gray page the detector frame and the canonical
    /// raster are the same bytes, so one buffer serves S1-S7; others pay a second conversion.
    static func decodePixels(_ image: CGImage)
        -> (raster: PipelinePageRaster?, frame: NativeOCRRGBAFrame?, conversions: Int) {
        let frame = NativeOCRCGImageAdapter.makeRGBAFrame(from: image)
        if let frame, canShare(image, frame: frame) {
            return (PipelinePageRaster(width: frame.width, height: frame.height, rgba: frame.bytes), frame, 1)
        }
        return (try? PipelinePageRaster(image), frame, frame == nil ? 1 : 2)
    }

    static func canShare(_ image: CGImage, frame: NativeOCRRGBAFrame) -> Bool {
        // Gray pages (common for manga scans) draw the same RGBA bytes into device RGB and sRGB too
        // (checked on macOS and the iOS simulator).
        guard frame.width <= 16_384, frame.height <= 16_384, frame.bytesPerRow == frame.width * 4,
              let space = image.colorSpace, space.name == CGColorSpace.sRGB || space.model == .monochrome
        else { return false }
        // An alpha-free source draws fully opaque: no scan needed.
        if !image.isMask, [.none, .noneSkipLast, .noneSkipFirst].contains(image.alphaInfo) { return true }
        return isOpaque(frame.bytes)
    }

    /// True when every alpha byte (offset 3 of each RGBA pixel) is 255.
    static func isOpaque(_ rgba: [UInt8]) -> Bool {
        rgba.withUnsafeBytes { raw -> Bool in
            let words = raw.bindMemory(to: UInt32.self)
            let alpha = UInt32(0xFF) << 24
            var index = 0
            while index < words.count {
                let end = min(words.count, index + 65_536)
                var combined = UInt32.max
                for word in words[index..<end] { combined &= word }
                guard combined & alpha == alpha else { return false }
                index = end
            }
            return true
        }
    }
}

enum PipelineFailure: Error { case maskSize }
