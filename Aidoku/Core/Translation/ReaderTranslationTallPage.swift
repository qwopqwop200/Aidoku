import CoreGraphics

/// Tall pages (webtoon strips) run as page-shaped row bands. Whole, a strip is shrunk to the detector's
/// 1120 px and the provider image's 1024 px long side until its lettering is a few pixels tall. A band ends
/// at the quietest row near its target height (a gutter between panels), so a balloon is rarely cut.
enum ReaderTranslationTallPage {
    /// Pages taller than `minimumAspect` widths are split into bands about `bandAspect` widths tall.
    static let minimumAspect = 2.5, bandAspect = 1.5

    /// Pixel row ranges of the bands; one range for a page that is not tall.
    static func bands(_ image: CGImage) -> [Range<Int>] {
        let width = image.width, height = image.height
        guard width > 0, Double(height) > minimumAspect * Double(width), let busy = rowBusy(image) else { return [0..<height] }
        return bands(height: height, band: Int(bandAspect * Double(width)), rowBusy: busy)
    }

    /// Each cut is the least busy row 0.6-1.2 bands past the previous one (nearest the target on ties);
    /// the rest past 1.4 bands is split again, so the last band is 0.4-1.4 bands tall.
    static func bands(height: Int, band: Int, rowBusy: (Int) -> Double) -> [Range<Int>] {
        guard band > 0 else { return [0..<height] }
        var cuts = [0]
        while let start = cuts.last, Double(height - start) > 1.4 * Double(band) {
            let low = start + Int(0.6 * Double(band)), high = min(height - Int(0.4 * Double(band)), start + Int(1.2 * Double(band)))
            let cut = (low...max(low, high)).min { (rowBusy($0), abs($0 - start - band)) < (rowBusy($1), abs($1 - start - band)) } ?? high
            cuts.append(cut)
        }
        cuts.append(height)
        return zip(cuts, cuts.dropFirst()).map { $0..<$1 }
    }

    /// Share of ink in each row (128 gray samples further than 40 levels from the row's median), every second
    /// pixel row, widest over ±1 sample. On real pages stacked into strips this cut through GT text at 2/556 cuts
    /// with webtoon-like 150 px gutters (variance over 64 samples: 5/571), 74/471 with none (163/475).
    private static func rowBusy(_ image: CGImage) -> ((Int) -> Double)? {
        let width = 128, height = max(1, image.height / 2)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = context.data else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        // Row 0 of the buffer is the image's top row.
        let ink = (0..<height).map { row -> Double in
            let values = (0..<width).map { Int(pixels[row * width + $0]) }
            let median = values.sorted()[width / 2]
            return Double(values.filter { abs($0 - median) > 40 }.count) / Double(width)
        }
        let busy = ink.indices.map { row in ink[max(0, row - 1)...min(height - 1, row + 1)].max() ?? 0 }
        let scale = Double(height) / Double(image.height)
        return { busy[min(height - 1, Int(Double($0) * scale))] }
    }

    static func bandKey(_ key: String, _ rows: Range<Int>) -> String { key + "-rows-\(rows.lowerBound)-\(rows.upperBound)" }

    static func crop(_ source: CGImage, _ rows: Range<Int>) -> CGImage? {
        source.cropping(to: CGRect(x: 0, y: rows.lowerBound, width: source.width, height: rows.count))
    }

    /// A page-sized canvas holding `source`; translated bands are drawn over it as they finish.
    static func canvas(_ source: CGImage) -> CGContext? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: source.width, height: source.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        return context
    }

    /// Core Graphics draws from the bottom-left corner.
    static func draw(_ part: CGImage, rows: Range<Int>, into canvas: CGContext) {
        canvas.draw(part, in: CGRect(x: 0, y: canvas.height - rows.upperBound, width: canvas.width, height: rows.count))
    }
}
