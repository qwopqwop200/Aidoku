import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Stored form of a rendered page: the restored (text-free) background of the regions S7 erased, as JPEG
/// patches, plus the placed text. A page rebuilds as the source raster with the patches drawn over it and
/// the text painted again (S10 only, a few ms), so a row is about 4% of a whole-page JPEG and untouched
/// art stays lossless. Rows written before this format are whole-page JPEGs.
///
/// Layout (little-endian UInt32): "ATP1", width, height, patch count, text byte count,
/// count x (x, y, width, height, byte count), the JPEGs, then the text (zlib JSON).
/// "ATP2" adds a tile byte count per patch and, after the JPEGs, each patch's 16 px tile bits (row-major,
/// LSB first; none = every tile): only those tiles are drawn, and the others are one flat colour in the JPEG,
/// so a patch stores just the pixels S7 changed (about a fifth smaller, untouched tiles stay the source's).
enum ReaderTranslationPagePatches {
    private static let magic = Data("ATP1".utf8)
    private static let tiledMagic = Data("ATP2".utf8)
    private static let tile = 16

    /// One painted item: S9's placement and the block fields S10 reads.
    private struct Text: Codable {
        var placed: PipelinePlacedText
        var style: PipelineStyle?
        var role: PipelineRole

        private enum CodingKeys: String, CodingKey { case placed = "p", style = "s", role = "r" }
    }
    private struct Stored { var width: Int, height: Int, patches: [(rect: CGRect, jpeg: Data, tiles: [Bool]?)], text: [Text] }

    static func isPatches(_ data: Data) -> Bool { data.starts(with: magic) || data.starts(with: tiledMagic) }
    static func isStoredPage(_ data: Data) -> Bool { isPatches(data) || data.starts(with: [0xFF, 0xD8, 0xFF]) }

    /// The row for a rendered page. Without `background` (the page was not restored in place) the
    /// painted page is stored whole.
    static func encode(_ output: CGImage, background: [PipelineBackgroundPatch]?, blocks: [PipelineBlock],
                       placed: [PipelinePlacedText]) -> Data? {
        let width = output.width, height = output.height
        guard width > 0, height > 0 else { return nil }
        var patches: [(rect: CGRect, jpeg: Data, tiles: [Bool]?)] = []
        var text = Data()
        if let background {
            for patch in background {
                let w = Int(patch.rect.width), h = Int(patch.rect.height)
                let tiles = patch.tiles.flatMap { $0.count == tileCount(w, h) ? $0 : nil }
                let rgba = tiles.map { flattened(patch.rgba, width: w, height: h, tiles: $0) } ?? patch.rgba
                guard let image = try? PipelinePageRaster.image(Data(rgba), width: w, height: h),
                      let jpeg = jpegData(image) else { return nil }
                patches.append((patch.rect, jpeg, tiles))
            }
            let byID = Dictionary(blocks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let items = placed.compactMap { item in byID[item.blockID].map { Text(placed: item, style: $0.style, role: $0.role) } }
            guard items.count == placed.count, let json = try? JSONEncoder().encode(items),
                  let packed = try? (json as NSData).compressed(using: .zlib) as Data else { return nil }
            text = packed
        } else {
            guard let jpeg = jpegData(output) else { return nil }
            patches = [(CGRect(x: 0, y: 0, width: width, height: height), jpeg, nil)]
        }
        let bits = patches.map { $0.tiles.map(packed) ?? Data() }
        let tiled = bits.contains { !$0.isEmpty }
        var row = tiled ? tiledMagic : magic
        for value in [width, height, patches.count, text.count] { append(value, to: &row) }
        for (patch, bits) in zip(patches, bits) {
            for value in [patch.rect.minX, patch.rect.minY, patch.rect.width, patch.rect.height] { append(Int(value), to: &row) }
            append(patch.jpeg.count, to: &row)
            if tiled { append(bits.count, to: &row) }
        }
        for patch in patches { row.append(patch.jpeg) }
        if tiled { bits.forEach { row.append($0) } }
        return row + text
    }

    private static func tileCount(_ width: Int, _ height: Int) -> Int { ((width + tile - 1) / tile) * ((height + tile - 1) / tile) }

    /// The patch with every unmarked tile set to the median colour of the marked pixels (cheap in the JPEG).
    private static func flattened(_ rgba: [UInt8], width: Int, height: Int, tiles: [Bool]) -> [UInt8] {
        let columns = (width + tile - 1) / tile
        var output = rgba
        var histogram = [Int](repeating: 0, count: 768)
        var count = 0
        output.withUnsafeMutableBufferPointer { pixels in
            histogram.withUnsafeMutableBufferPointer { bins in
                // Spans of one tile row: (start x, end x, marked).
                for y in 0..<height {
                    let row = (y / tile) * columns, line = y * width * 4
                    for column in 0..<columns where tiles[row + column] {
                        let end = min(width, (column + 1) * tile)
                        var i = line + column * tile * 4
                        for _ in column * tile..<end {
                            bins[Int(pixels[i])] += 1; bins[256 + Int(pixels[i + 1])] += 1; bins[512 + Int(pixels[i + 2])] += 1
                            i += 4
                        }
                        count += end - column * tile
                    }
                }
                var fill: [UInt8] = [255, 255, 255]
                for channel in 0..<3 {
                    var seen = 0
                    for value in 0..<256 {
                        seen += bins[channel * 256 + value]
                        if seen * 2 >= count { fill[channel] = UInt8(value); break }
                    }
                }
                for y in 0..<height {
                    let row = (y / tile) * columns, line = y * width * 4
                    for column in 0..<columns where !tiles[row + column] {
                        var i = line + column * tile * 4
                        for _ in column * tile..<min(width, (column + 1) * tile) {
                            pixels[i] = fill[0]; pixels[i + 1] = fill[1]; pixels[i + 2] = fill[2]
                            i += 4
                        }
                    }
                }
            }
        }
        return output
    }

    private static func packed(_ tiles: [Bool]) -> Data {
        var bytes = [UInt8](repeating: 0, count: (tiles.count + 7) / 8)
        for (index, on) in tiles.enumerated() where on { bytes[index / 8] |= 1 << (index % 8) }
        return Data(bytes)
    }

    /// The stored page. Patches need the page's `source`; a whole-page JPEG row does not.
    static func decode(_ data: Data, source: CGImage?) -> CGImage? {
        guard isPatches(data) else { return image(data) }
        guard let source, let stored = parse(data), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let width = stored.width, height = stored.height
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            // The same draw as PipelineRemovalMask.rgbaBytes, so unpatched pixels equal the rendered page.
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            context.setBlendMode(.copy)
            context.interpolationQuality = .none
            for patch in stored.patches {
                guard let image = image(patch.jpeg), image.width == Int(patch.rect.width),
                      image.height == Int(patch.rect.height) else { return false }
                var rect = patch.rect
                rect.origin.y = CGFloat(height) - rect.maxY
                guard let tiles = patch.tiles else { context.draw(image, in: rect); continue }
                // Only the marked tiles: the rest of the rect keeps the source.
                let columns = (Int(patch.rect.width) + tile - 1) / tile
                let cells = tiles.indices.filter { tiles[$0] }.map { index -> CGRect in
                    let x = (index % columns) * tile, y = (index / columns) * tile
                    let w = min(tile, Int(patch.rect.width) - x), h = min(tile, Int(patch.rect.height) - y)
                    return CGRect(x: Int(rect.minX) + x, y: Int(rect.maxY) - y - h, width: w, height: h)
                }
                context.saveGState()
                context.clip(to: cells)
                context.draw(image, in: rect)
                context.restoreGState()
            }
            return true
        }
        guard drawn else { return nil }
        let blocks = stored.text.map { item in
            PipelineBlock(id: item.placed.blockID, lines: [], bounds: item.placed.frame, polygon: [], vertical: item.placed.vertical,
                    readingOrder: 0, sourceText: "", role: item.role, style: item.style)
        }
        return PipelinePainter.paint(pixels: &bytes, width: width, height: height, blocks: blocks, placed: stored.text.map(\.placed))
    }

    // MARK: Bytes

    private static func parse(_ data: Data) -> Stored? {
        let data = Data(data)  // zero-based indices
        func value(_ index: Int) -> Int? {
            let offset = magic.count + index * 4
            guard offset + 4 <= data.count else { return nil }
            return Int(data[offset]) | Int(data[offset + 1]) << 8 | Int(data[offset + 2]) << 16 | Int(data[offset + 3]) << 24
        }
        guard let width = value(0), let height = value(1), let count = value(2), let textBytes = value(3),
              width > 0, height > 0, width <= 16_384, height <= 16_384, count <= 4_096 else { return nil }
        let tiled = data.starts(with: tiledMagic), fields = tiled ? 6 : 5
        var offset = magic.count + (4 + count * fields) * 4
        var patches: [(rect: CGRect, jpeg: Data, tiles: [Bool]?)] = []
        var tileBytes: [Int] = []
        for index in 0..<count {
            let field = 4 + index * fields
            guard let x = value(field), let y = value(field + 1), let w = value(field + 2), let h = value(field + 3),
                  let length = value(field + 4), w > 0, h > 0, x + w <= width, y + h <= height,
                  offset + length <= data.count else { return nil }
            if tiled {
                guard let bits = value(field + 5), bits == 0 || bits == (tileCount(w, h) + 7) / 8 else { return nil }
                tileBytes.append(bits)
            }
            patches.append((CGRect(x: x, y: y, width: w, height: h), data.subdata(in: offset..<offset + length), nil))
            offset += length
        }
        for (index, bits) in tileBytes.enumerated() where bits > 0 {
            guard offset + bits <= data.count else { return nil }
            let bytes = [UInt8](data.subdata(in: offset..<offset + bits))
            let n = tileCount(Int(patches[index].rect.width), Int(patches[index].rect.height))
            patches[index].tiles = (0..<n).map { bytes[$0 / 8] & (1 << ($0 % 8)) != 0 }
            offset += bits
        }
        guard offset + textBytes == data.count else { return nil }
        var text: [Text] = []
        if textBytes > 0 {
            guard let json = try? (data.subdata(in: offset..<data.count) as NSData).decompressed(using: .zlib) as Data,
                  let items = try? JSONDecoder().decode([Text].self, from: json) else { return nil }
            text = items
        }
        return Stored(width: width, height: height, patches: patches, text: text)
    }

    private static func append(_ value: Int, to data: inout Data) {
        withUnsafeBytes(of: UInt32(value).littleEndian) { data.append(contentsOf: $0) }
    }

    private static func jpegData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    private static func image(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}
