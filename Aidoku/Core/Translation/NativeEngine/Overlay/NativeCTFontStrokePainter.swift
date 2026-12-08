import Foundation
import CoreGraphics
import CoreText

/// Strokes each glyph run of a fill-colored line with an explicit outline width,
/// using the native text-matrix orientation. A refusal leaves the caller's
/// CTLineDraw fallback responsible for the entire line.
enum NativeCTFontStrokePainter {
    typealias Shared = NativeCTFontHorizontalFillPainter

    /// The outline is `additionalFillStrokeWidth` wide in each run's foreground
    /// color; the caller paints the fill separately.
    static func prepare(line: CTLine, additionalFillStrokeWidth: CGFloat) -> Shared.PreparedLine? {
        var records: [Shared.Run] = []
        var glyphCount = 0
        let additional = additionalFillStrokeWidth.isFinite && additionalFillStrokeWidth > 0
            ? additionalFillStrokeWidth : 0
        // Validate all runs before touching the CGContext: no partial fallback.
        for raw in CTLineGetGlyphRuns(line) as! [CTRun] {
            let attrs = CTRunGetAttributes(raw) as NSDictionary
            guard let font = Shared.plainFont(raw, attrs) else { return nil }
            let fontSize = CTFontGetSize(font)
            let percent = additional * 100 / fontSize
            guard percent.isFinite else { return nil }
            // A non-positive or non-finite requested width contributes no outline.
            if percent == 0 { continue }
            guard let stroke = Shared.foregroundColor(attrs) else { return nil }
            let lineWidth = abs(percent) * fontSize / 100
            guard lineWidth.isFinite, lineWidth > 0, let run = Shared.glyphs(raw, glyphCount: &glyphCount) else { return nil }
            // Inverse textMatrix(d=-1) preserves the original CTLine geometry.
            records.append(.init(font: font, glyphs: run.glyphs, positions: run.positions.map { CGPoint(x: $0.x, y: -$0.y) },
                color: stroke, lineWidth: lineWidth))
        }
        return Shared.PreparedLine(records: records)
    }

    @discardableResult
    static func draw(prepared: Shared.PreparedLine, context: CGContext, anchor: CGPoint) -> Bool {
        guard anchor.x.isFinite, anchor.y.isFinite, Float(anchor.x).isFinite, Float(anchor.y).isFinite else { return false }
        Shared.withGlyphState(context, mode: .stroke) {
            context.translateBy(x: CGFloat(Float(anchor.x)), y: CGFloat(Float(anchor.y)))
            // Round joins: thick outlines grow no spikes at sharp glyph corners (the
            // legacy source-outline paint). Scoped to the saved glyph state.
            context.setLineJoin(.round)
            for record in prepared.records {
                context.saveGState()
                context.setStrokeColor(record.color)
                context.setLineWidth(record.lineWidth)
                CTFontDrawGlyphs(record.font, record.glyphs, record.positions, record.glyphs.count, context)
                context.restoreGState()
            }
        }
        return true
    }
}
