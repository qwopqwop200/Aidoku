import CoreGraphics
import CoreText
import Foundation

// S10: paint placed translations over the restored page with the native glyph painters (stroke,
// then fill; CTLineDraw as fallback). Items whose clips share no pixel paint concurrently into the
// same bitmap, so every pixel is written by the same items in the same order.
enum PipelinePainter {
    static func paint(background: CGImage, blocks: [PipelineBlock], placed: [PipelinePlacedText]) -> CGImage {
        let width = background.width, height = background.height
        guard width > 0, height > 0, !placed.isEmpty,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return background }
        // A canonical background is cloned copy-on-write into an owned buffer that becomes the
        // output image: only the pages the text touches are ever copied.
        if let canvas = Canvas(cloning: background, space: space) {
            if let context = bitmap(canvas.bytes, width: width, height: height, bytesPerRow: canvas.stride, space: space) {
                draw(blocks: blocks, placed: placed, into: context, space: space)
                if let image = canvas.image(width: width, height: height, space: space) { return image }
            }
            canvas.release()
        }
        return paintCopy(background: background, blocks: blocks, placed: placed, space: space)
    }

    private static func paintCopy(background: CGImage, blocks: [PipelineBlock], placed: [PipelinePlacedText],
                                  space: CGColorSpace) -> CGImage {
        let width = background.width, height = background.height
        guard let context = bitmap(nil, width: width, height: height, bytesPerRow: 0, space: space) else { return background }
        if !copyPixels(of: background, into: context) {
            context.draw(background, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        draw(blocks: blocks, placed: placed, into: context, space: space)
        return context.makeImage() ?? background
    }

    /// `paint(background:)` in place over canonical page bytes (`PipelinePageRaster` layout), so no
    /// second page bitmap is made; the result wraps `pixels` (nil when they do not form an image).
    static func paint(pixels: inout [UInt8], width: Int, height: Int, blocks: [PipelineBlock],
                      placed: [PipelinePlacedText]) -> CGImage? {
        guard width > 0, height > 0, pixels.count == width * height * 4 else { return nil }
        if !placed.isEmpty, let space = CGColorSpace(name: CGColorSpace.sRGB) {
            pixels.withUnsafeMutableBytes { bytes in
                guard let context = bitmap(bytes.baseAddress, width: width, height: height, bytesPerRow: width * 4,
                                           space: space) else { return }
                draw(blocks: blocks, placed: placed, into: context, space: space)
            }
        }
        return try? PipelinePageRaster.image(owning: pixels, width: width, height: height)
    }

    /// Paints `placed` over the background already in `context` (a fresh bitmap in default state).
    private static func draw(blocks: [PipelineBlock], placed: [PipelinePlacedText], into context: CGContext,
                             space: CGColorSpace) {
        let width = context.width, height = context.height
        let page = CGRect(x: 0, y: 0, width: width, height: height)
        configure(context, height: height, page: page)
        let byID = Dictionary(blocks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let house = houseOutline(blocks)
        let metrics = PipelineLayout.metrics()
        var fonts: [String: CTFont] = [:]
        let jobs: [Job] = placed.compactMap { item -> Job? in
            guard item.fontPixels.isFinite, item.fontPixels > 0, let block = byID[item.blockID] else { return nil }
            let bold = PipelineLayout.isBold(block), key = "\(item.fontPixels)-\(bold)"
            let font = fonts[key] ?? PipelineLayout.font(size: item.fontPixels, bold: bold)
            fonts[key] = font
            // Sampled before any text is drawn, so every job reads the restored background.
            let samples = sampledColours(context, under: item.frame)
            let paint = legible(block: block, fontPixels: item.fontPixels, background: sampledBackground(context, under: item.frame),
                                samples: samples, house: house)
            return Job(item: item, block: block, font: font, clip: item.bounds.insetBy(dx: -paint.reach, dy: -paint.reach).intersection(page),
                       paint: paint)
        }
        let groups = independentGroups(jobs.map(\.clip))
        // Further views of the same bitmap, each in the same state as `context`.
        let tiles = groups.count > 1 ? groups.indices.compactMap { _ in
            bitmap(context.data, width: width, height: height, bytesPerRow: context.bytesPerRow, space: space)
        } : []
        if context.data != nil, tiles.count == groups.count, groups.count > 1 {
            let views = Tiles(contexts: tiles)
            DispatchQueue.concurrentPerform(iterations: groups.count) { group in
                let tile = views.contexts[group]
                configure(tile, height: height, page: page)
                for index in groups[group] { draw(jobs[index], metrics: metrics, context: tile, page: page) }
            }
        } else {
            for job in jobs { draw(job, metrics: metrics, context: context, page: page) }
        }
    }

    /// An sRGB RGBA8 premultipliedLast bitmap over `data` (a fresh buffer when nil).
    private static func bitmap(_ data: UnsafeMutableRawPointer?, width: Int, height: Int, bytesPerRow: Int,
                               space: CGColorSpace) -> CGContext? {
        CGContext(data: data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    /// The canonical background format (as produced by PipelinePageRaster) in `space`.
    private static func isCanonical(_ image: CGImage, space: CGColorSpace) -> Bool {
        let order = image.bitmapInfo.intersection(.byteOrderMask)
        return image.bitsPerComponent == 8 && image.bitsPerPixel == 32 && image.alphaInfo == .premultipliedLast
            && (order.rawValue == CGImageByteOrderInfo.orderDefault.rawValue
                || order.rawValue == CGImageByteOrderInfo.order32Big.rawValue)
            && !image.bitmapInfo.contains(.floatComponents) && image.decode == nil && !image.isMask
            && image.colorSpace.map { CFEqual($0, space) } == true
    }

    /// Page-aligned VM buffer holding a clone of a canonical background (sRGB RGBA8 premultipliedLast,
    /// as produced by PipelinePageRaster), with the source row stride.
    private struct Canvas {
        let bytes: UnsafeMutableRawPointer
        let stride: Int
        let size: Int

        init?(cloning image: CGImage, space: CGColorSpace) {
            guard isCanonical(image, space: space), let data = image.dataProvider?.data else { return nil }
            // Rows padded to 32 bytes, as a `CGContext` with automatic row bytes lays them out.
            let rowBytes = image.width * 4, stride = (rowBytes + 31) / 32 * 32, sourceStride = image.bytesPerRow
            let length = (image.height - 1) * sourceStride + rowBytes
            guard image.height > 0, sourceStride >= rowBytes, CFDataGetLength(data) >= length,
                  let source = CFDataGetBytePtr(data) else { return nil }
            let page = Int(vm_page_size)
            let size = (image.height * stride + page - 1) / page * page
            var address: vm_address_t = 0
            guard vm_allocate(mach_task_self_, &address, vm_size_t(size), VM_FLAGS_ANYWHERE) == KERN_SUCCESS,
                  let bytes = UnsafeMutableRawPointer(bitPattern: UInt(address)) else { return nil }
            if sourceStride == stride {
                // Whole source pages are mapped copy-on-write; the unaligned rest is copied.
                var copied = 0
                if UInt(bitPattern: source) % UInt(page) == 0, length >= page {
                    let aligned = length / page * page
                    if vm_copy(mach_task_self_, vm_address_t(UInt(bitPattern: source)), vm_size_t(aligned), address)
                        == KERN_SUCCESS { copied = aligned }
                }
                if copied < length { (bytes + copied).copyMemory(from: source + copied, byteCount: length - copied) }
            } else {
                for row in 0..<image.height {
                    (bytes + row * stride).copyMemory(from: source + row * sourceStride, byteCount: rowBytes)
                }
            }
            self.bytes = bytes
            self.stride = stride
            self.size = size
        }

        func release() {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: bytes)), vm_size_t(size))
        }

        /// The painted buffer as an image (the format `CGContext.makeImage` gives); owns the buffer.
        func image(width: Int, height: Int, space: CGColorSpace) -> CGImage? {
            // vm_deallocate rounds the length up to the whole pages allocated.
            guard let provider = CGDataProvider(dataInfo: nil, data: bytes, size: height * stride, releaseData: { _, data, length in
                vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: data)), vm_size_t(length))
            }) else { return nil }
            return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
                           space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                           provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
    }

    private struct Job: @unchecked Sendable {
        let item: PipelinePlacedText
        let block: PipelineBlock
        let font: CTFont
        let clip: CGRect
        let paint: Paint
    }

    struct Paint {
        var fill: CGColor
        var stroke: CGColor?
        var strokeWidth: CGFloat
        /// How far (px) the drawing may run past the frame: 2, or a page-colour halo's whole width.
        var reach: CGFloat = 2
    }

    // MARK: - Legibility

    /// Minimum contrast (WCAG ratio) of the painted text against the restored background (`paintContrast`).
    static var minimumContrast: CGFloat { PipelineTuning.current.paintContrast }
    /// Width of an added legibility halo (fits the item clip, 2 px outside the frame).
    static func haloWidth(_ fontPixels: CGFloat) -> CGFloat { min(2, max(1, fontPixels * 0.06)) }
    /// Share of the frame's samples on low-contrast ground that earns the text an outline.
    static let mixedShare: CGFloat = 0.1
    /// Text this large (px) takes a `largeHaloEm` halo on mixed ground instead of 2 px.
    static let largeHalo: CGFloat = 75, largeHaloEm: CGFloat = 0.08
    /// Text this large (px) on ground under `camouflaged` contrast takes a `largeHaloEm` halo.
    static let camouflagedHalo: CGFloat = 40, camouflaged: CGFloat = 1.4
    /// Width (em) of a halo in the page's own outline colour.
    static let houseHaloEm: CGFloat = 0.12
    /// A source outline under this contrast with its fill is a blend of fill and paper, not an outline.
    static let blendedOutline: CGFloat = 2.4
    /// Painted outline width over the width the layout reserves for it.
    static let outlineScale: CGFloat = 1.5

    static func luminance(_ rgb: PipelineRGB) -> CGFloat {
        func linear(_ value: UInt8) -> CGFloat {
            let c = CGFloat(value) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb.r) + 0.7152 * linear(rgb.g) + 0.0722 * linear(rgb.b)
    }

    static func contrast(_ a: PipelineRGB, _ b: PipelineRGB) -> CGFloat {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// The source style made legible on `background`: low-contrast text without a source outline that
    /// separates it from its fill gets the black or white outline that best separates fill (0.85) and
    /// background (0.15). A source outline is the artist's choice for that background and is kept.
    static func legible(block: PipelineBlock, fontPixels: CGFloat, background: PipelineRGB?, samples: [PipelineRGB] = [],
                        house: PipelineRGB? = nil) -> Paint {
        let style = legibleStyle(block: block, fontPixels: fontPixels, background: background, samples: samples, house: house)
        // A halo in the page's outline colour is drawn whole; other halos keep the 2 px reach they were tuned with.
        let paged = house != nil && style.stroke == house && block.style?.strokeColor != house
        // Outlines are painted `outlineScale` times their layout width; the extra runs past the frame (2026-12-08: user asked
        // for thicker outlines), so the clip reaches that much further.
        let width = style.strokeWidth * outlineScale, extra = width - style.strokeWidth
        return Paint(fill: color(style.fill), stroke: style.stroke.map(color), strokeWidth: width,
                     reach: (paged ? max(2, style.strokeWidth + 1) : 2) + extra)
    }

    /// `legible` in sRGB bytes (without a style: black text with a white outline).
    static func legibleStyle(block: PipelineBlock, fontPixels: CGFloat, background: PipelineRGB?,
                             samples: [PipelineRGB] = [], house: PipelineRGB? = nil) -> (fill: PipelineRGB, stroke: PipelineRGB?, strokeWidth: CGFloat) {
        let black = PipelineRGB(r: 0, g: 0, b: 0), white = PipelineRGB(r: 255, g: 255, b: 255)
        let fill = block.style?.textColor ?? black
        let stroke = block.style == nil ? white : block.style?.strokeColor
        let width = PipelineLayout.strokeWidth(for: block, fontPixels: fontPixels)
        // A source outline barely apart from its fill is the fill blended into the paper, misread as an outline (pages 0722,
        // 0723: red and magenta text with pink outlines at 1.95 and 1.48 beside white-outlined text in the same balloon).
        // The page's own outline colour takes its place, or black or white, whichever parts the fill more.
        if let text = block.style?.textColor, let outline = block.style?.strokeColor, width > 0, contrast(outline, text) < blendedOutline {
            let edge = [house, black, white].compactMap { $0 }.first { contrast($0, text) >= blendedOutline }
                ?? (contrast(black, text) >= contrast(white, text) ? black : white)
            // At the source outline's width (page 0609: the same pink-on-pink block, 10.5 -> 8.1 px, user's pick).
            return (fill, edge, width)
        }
        guard var background, let text = block.style?.textColor else { return (fill, stroke, width) }
        let mixed = contrast(text, background) >= minimumContrast
        if mixed {
            // Part of the frame on low-contrast ground (text run over dark art from a light plate) counts as that
            // ground when it is at least `mixedShare` of the samples (page 0146: black text half over dark art).
            let low = samples.filter { contrast(text, $0) < minimumContrast }
            // Large text takes it from any low sample: a halo at its size stays visible (page 0200).
            let least = fontPixels >= largeHalo ? 1 : mixedShare * CGFloat(samples.count)
            guard !samples.isEmpty, !low.isEmpty, CGFloat(low.count) >= least else { return (fill, stroke, width) }
            func median(_ values: [UInt8]) -> UInt8 { values.sorted()[values.count / 2] }
            background = PipelineRGB(r: median(low.map(\.r)), g: median(low.map(\.g)), b: median(low.map(\.b)))
        }
        if let outline = block.style?.strokeColor, width > 0, contrast(outline, text) >= PipelineTuning.current.paintOutlineKeep {
            return (fill, stroke, width)
        }
        func score(_ edge: PipelineRGB) -> CGFloat { 0.85 * contrast(text, edge) + 0.15 * contrast(background, edge) }
        var edge = score(black) >= score(white) ? black : white
        // The page's own outline colour instead when it is a different tone and still parts the fill (pages 0256, 0282:
        // orange lines over orange hair took a black halo beside the page's white-outlined lettering).
        if let house, contrast(house, edge) >= 3, contrast(text, house) >= minimumContrast {
            // Thicker than a black or white halo: the page's tone sits closer to the art behind it.
            return (fill, house, max(width, fontPixels * houseHaloEm))
        }
        // A partly covered frame takes the widest halo the clip holds: its ground changes under the line.
        // Large text keeps a mixed-ground halo in proportion (page 0200: 2 px lost round 79 px letters over art).
        let partial: CGFloat = fontPixels >= largeHalo ? fontPixels * largeHaloEm : 2
        // Text from 40 px with no source outline on its own colour (contrast under 1.4) takes the `largeHaloEm` halo too: 2 px round 50 px
        // letters left them unread (pages 0256, 0425: orange text on orange art).
        if !mixed, width == 0, fontPixels >= camouflagedHalo, contrast(text, background) < camouflaged {
            return (fill, edge, max(width, fontPixels * largeHaloEm))
        }
        return (fill, edge, max(width, mixed ? partial : haloWidth(fontPixels)))
    }

    /// The outline colour most of the page's outlined source lettering uses (nil when none has one).
    static func houseOutline(_ blocks: [PipelineBlock]) -> PipelineRGB? {
        var counts: [Int: (PipelineRGB, Int)] = [:]
        for block in blocks {
            guard let style = block.style, let outline = style.strokeColor, style.strokeWidth > 0 else { continue }
            let key = Int(outline.r / 32) << 6 | Int(outline.g / 32) << 3 | Int(outline.b / 32)
            counts[key] = (counts[key]?.0 ?? outline, (counts[key]?.1 ?? 0) + 1)
        }
        // Ties go to the lower colour key, so the pick never depends on dictionary order.
        return counts.max { ($0.value.1, -$0.key) < ($1.value.1, -$1.key) }?.value.0
    }

    /// What `paint(pixels:)` will paint each placed block with over the restored background in `pixels`
    /// (called before painting; the host's page records).
    static func records(pixels: inout [UInt8], width: Int, height: Int, blocks: [PipelineBlock],
                        placed: [PipelinePlacedText]) -> [PipelinePaintRecord] {
        guard width > 0, height > 0, pixels.count == width * height * 4, !placed.isEmpty,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return [] }
        let byID = Dictionary(blocks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let house = houseOutline(blocks)
        return pixels.withUnsafeMutableBytes { bytes -> [PipelinePaintRecord] in
            guard let context = bitmap(bytes.baseAddress, width: width, height: height, bytesPerRow: width * 4, space: space) else {
                return []
            }
            return placed.compactMap { item in
                guard item.fontPixels.isFinite, item.fontPixels > 0, let block = byID[item.blockID] else { return nil }
                let background = sampledBackground(context, under: item.frame)
                let style = legibleStyle(block: block, fontPixels: item.fontPixels, background: background,
                                         samples: sampledColours(context, under: item.frame), house: house)
                return PipelinePaintRecord(blockID: item.blockID, fill: style.fill, stroke: style.stroke, strokeWidth: style.strokeWidth,
                                           background: background)
            }
        }
    }

    /// Median colour of a 5 x 5 sample grid under `frame` in the (opaque, top-row-first) bitmap.
    static func sampledBackground(_ context: CGContext, under frame: CGRect) -> PipelineRGB? {
        let samples = sampledColours(context, under: frame)
        guard !samples.isEmpty else { return nil }
        func median(_ values: [UInt8]) -> UInt8 { values.sorted()[values.count / 2] }
        return PipelineRGB(r: median(samples.map(\.r)), g: median(samples.map(\.g)), b: median(samples.map(\.b)))
    }

    /// The 5 x 5 sample grid under `frame`.
    static func sampledColours(_ context: CGContext, under frame: CGRect) -> [PipelineRGB] {
        guard let data = context.data, context.bitsPerPixel == 32, frame.width >= 1, frame.height >= 1,
              frame.minX.isFinite, frame.minY.isFinite else { return [] }
        let bytes = data.assumingMemoryBound(to: UInt8.self), stride = context.bytesPerRow
        var r: [UInt8] = [], g: [UInt8] = [], b: [UInt8] = []
        for i in 0..<5 {
            for j in 0..<5 {
                let x = Int(frame.minX + frame.width * (CGFloat(i) + 0.5) / 5)
                let y = Int(frame.minY + frame.height * (CGFloat(j) + 0.5) / 5)
                guard x >= 0, y >= 0, x < context.width, y < context.height else { continue }
                let offset = y * stride + x * 4
                r.append(bytes[offset]); g.append(bytes[offset + 1]); b.append(bytes[offset + 2])
            }
        }
        return zip(zip(r, g), b).map { PipelineRGB(r: $0.0, g: $0.1, b: $1) }
    }

    /// Each context is used by exactly one concurrent iteration.
    private struct Tiles: @unchecked Sendable {
        let contexts: [CGContext]
    }

    /// Top-left page coordinates, antialiased, clipped to the page (matches PipelineLayout).
    private static func configure(_ context: CGContext, height: Int, page: CGRect) {
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.setShouldAntialias(true)
        context.clip(to: page)
    }

    /// Groups of item indices (paint order) whose pixel-widened clips overlap, directly or by chain;
    /// an invalid clip keeps every item in one group.
    static func independentGroups(_ clips: [CGRect]) -> [[Int]] {
        guard !clips.isEmpty else { return [] }
        var cells: [CGRect] = []
        for clip in clips {
            guard !clip.isNull, !clip.isEmpty, clip.minX.isFinite, clip.minY.isFinite,
                  clip.maxX.isFinite, clip.maxY.isFinite else { return [Array(clips.indices)] }
            cells.append(CGRect(x: floor(clip.minX) - 1, y: floor(clip.minY) - 1,
                                width: ceil(clip.maxX) - floor(clip.minX) + 2,
                                height: ceil(clip.maxY) - floor(clip.minY) + 2))
        }
        var parent = Array(clips.indices)
        func root(_ index: Int) -> Int {
            var index = index
            while parent[index] != index { parent[index] = parent[parent[index]]; index = parent[index] }
            return index
        }
        for index in cells.indices {
            for other in cells.indices where other > index {
                let overlap = cells[index].intersection(cells[other])
                if !overlap.isNull, overlap.width > 0, overlap.height > 0 { parent[root(other)] = root(index) }
            }
        }
        var groups: [Int: [Int]] = [:]
        var order: [Int] = []
        for index in clips.indices {
            let key = root(index)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(index)
        }
        return order.map { groups[$0]! }
    }

    /// Copies a same-format background (as produced by PipelinePageRaster) into the fresh bitmap: the
    /// bytes a source-over draw would give, without the compositing pass.
    static func copyPixels(of image: CGImage, into context: CGContext) -> Bool {
        guard image.width == context.width, image.height == context.height,
              let contextSpace = context.colorSpace, isCanonical(image, space: contextSpace),
              context.bitsPerPixel == 32, context.bitsPerComponent == 8, context.alphaInfo == .premultipliedLast,
              let destination = context.data, let data = image.dataProvider?.data
        else { return false }
        let rowBytes = image.width * 4, sourceStride = image.bytesPerRow, destinationStride = context.bytesPerRow
        guard sourceStride >= rowBytes, destinationStride >= rowBytes,
              CFDataGetLength(data) >= (image.height - 1) * sourceStride + rowBytes,
              let source = CFDataGetBytePtr(data) else { return false }
        if sourceStride == destinationStride {
            destination.copyMemory(from: source, byteCount: (image.height - 1) * sourceStride + rowBytes)
        } else {
            for row in 0..<image.height {
                (destination + row * destinationStride).copyMemory(from: source + row * sourceStride, byteCount: rowBytes)
            }
        }
        return true
    }

    static func color(_ rgb: PipelineRGB) -> CGColor {
        CGColor(srgbRed: CGFloat(rgb.r) / 255, green: CGFloat(rgb.g) / 255, blue: CGFloat(rgb.b) / 255, alpha: 1)
    }

    /// Fill and optional stroke colours; without a style, black text with a white outline.
    static func paints(for block: PipelineBlock) -> (fill: CGColor, stroke: CGColor?) {
        guard let style = block.style else {
            return (CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1), CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        }
        return (color(style.textColor), style.strokeColor.map(color))
    }

    /// Baseline origins (top-left page coordinates) and shaped lines: one per horizontal line, one
    /// per vertical character.
    private static func runs(for item: PipelinePlacedText, stroke: CGFloat, metrics: PipelineLayout.FontMetrics,
                             font: CTFont, color: CGColor, leading: Bool) -> [(text: String, origin: CGPoint, line: CTLine)] {
        let size = item.fontPixels
        let ascent = metrics.ascent * size, glyph = (metrics.ascent + metrics.descent) * size
        var result: [(String, CGPoint, CTLine)] = []
        if !item.vertical {
            let lineHeight = size * PipelineLayout.lineHeightEm
            for (index, text) in item.lines.enumerated() {
                let shaped = line(text, font: font, color: color)
                let width = CGFloat(CTLineGetTypographicBounds(shaped, nil, nil, nil))
                let top = item.frame.minY + stroke + CGFloat(index) * lineHeight   // this line's ink top
                // Leading lines start at the frame's left edge; other text is centred.
                let x = leading ? item.frame.minX + stroke : item.frame.midX - width / 2
                result.append((text, CGPoint(x: x, y: top + size * PipelineLayout.inkAscentEm), shaped))
            }
            return result
        }
        let columnWidth = size * PipelineLayout.lineHeightEm, cell = size * PipelineLayout.verticalAdvanceEm
        for (column, text) in item.lines.enumerated() {
            let centre = item.frame.maxX - stroke - size / 2 - CGFloat(column) * columnWidth
            var y = item.frame.minY + stroke
            for character in verticalForms(text) {
                if character == " " { y += cell / 2; continue }
                let string = String(character)
                let shaped = line(string, font: font, color: color)
                let width = CGFloat(CTLineGetTypographicBounds(shaped, nil, nil, nil))
                result.append((string, CGPoint(x: centre - width / 2, y: y + (cell - glyph) / 2 + ascent), shaped))
                y += cell
            }
        }
        return result
    }

    /// Vertical presentation forms for punctuation in a column; "..." becomes one vertical ellipsis.
    static func verticalForms(_ text: String) -> String {
        String(text.replacingOccurrences(of: "...", with: "…").map { verticalForm[$0] ?? $0 })
    }

    private static let verticalForm: [Character: Character] = [
        "…": "︙", "‥": "︰", "「": "﹁", "」": "﹂", "『": "﹃", "』": "﹄", "“": "﹁", "”": "﹂", "‘": "﹃", "’": "﹄",
        "(": "︵", ")": "︶", "（": "︵", "）": "︶", "[": "﹇", "]": "﹈", "【": "︻", "】": "︼", "〈": "︿", "〉": "﹀",
        "《": "︽", "》": "︾", "—": "︱", "―": "︱", "─": "︱", "ー": "︱", ",": "︐", "、": "︑", "。": "︒", ".": "︒",
        ":": "︓", ";": "︔", "~": "≀", "～": "≀"
    ]

    private static func line(_ text: String, font: CTFont, color: CGColor) -> CTLine {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    private static func draw(_ job: Job, metrics: PipelineLayout.FontMetrics, context: CGContext, page: CGRect) {
        let item = job.item, font = job.font
        let fill = job.paint.fill, strokeColor = job.paint.stroke
        let stroke = PipelineLayout.strokeWidth(for: job.block, fontPixels: item.fontPixels)
        let outline = job.paint.strokeWidth
        let runs = runs(for: item, stroke: stroke, metrics: metrics, font: font, color: fill,
                        leading: item.leading ?? (job.block.role == .narration))
        context.saveGState()
        context.clip(to: job.clip)
        if let angle = item.angle, angle != 0 {
            context.translateBy(x: item.frame.midX, y: item.frame.midY)
            context.rotate(by: angle)
            context.translateBy(x: -item.frame.midX, y: -item.frame.midY)
        }
        if outline > 0, let strokeColor {
            for run in runs {
                let shaped = line(run.text, font: font, color: strokeColor)
                if let prepared = NativeCTFontStrokePainter.prepare(line: shaped, additionalFillStrokeWidth: outline * 2) {
                    NativeCTFontStrokePainter.draw(prepared: prepared, context: context, anchor: run.origin)
                } else {
                    fallback(run.text, font: font, attributes: [
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String): strokeColor,
                        NSAttributedString.Key(kCTStrokeColorAttributeName as String): strokeColor,
                        NSAttributedString.Key(kCTStrokeWidthAttributeName as String): outline * 200 / item.fontPixels
                    ], origin: run.origin, context: context)
                }
            }
        }
        for run in runs {
            if let prepared = NativeCTFontHorizontalFillPainter.prepare(line: run.line) {
                NativeCTFontHorizontalFillPainter.draw(prepared: prepared, context: context, anchor: run.origin)
            } else {
                fallback(run.text, font: font, attributes: [
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): fill
                ], origin: run.origin, context: context)
            }
        }
        context.restoreGState()
    }

    private static func fallback(_ text: String, font: CTFont, attributes: [NSAttributedString.Key: Any],
                                 origin: CGPoint, context: CGContext) {
        var attributes = attributes
        attributes[NSAttributedString.Key(kCTFontAttributeName as String)] = font
        let shaped = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let matrix = context.textMatrix, position = context.textPosition
        context.textMatrix = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 0)
        context.textPosition = origin
        CTLineDraw(shaped, context)
        context.textMatrix = matrix
        context.textPosition = position
    }
}
