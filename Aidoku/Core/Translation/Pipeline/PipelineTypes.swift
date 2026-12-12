import CoreGraphics
import Foundation

/// One input page in original-image pixel coordinates (top-left origin).
struct PipelinePage: Sendable {
    let id: String
    let image: CGImage
    /// The book's reading direction; S4 orders blocks and panels by it.
    var readingDirection: PipelineReadingDirection = .rightToLeft
    var width: Int { image.width }
    var height: Int { image.height }
}

/// A fitted resource file: the bundle copy, then $AIDOKU_PIPELINE_ROOT/Aidoku/Resources/Translation (the Mac host).
enum PipelineResource {
    /// The first candidate `NAME.json` that decodes and passes `accept`.
    static func decoded<T: Decodable>(_ name: String, accept: (T) -> Bool = { _ in true }) -> T? {
        var urls = [Bundle.main.url(forResource: name, withExtension: "json")].compactMap { $0 }
        if let root = ProcessInfo.processInfo.environment["AIDOKU_PIPELINE_ROOT"] {
            urls.append(URL(fileURLWithPath: root).appendingPathComponent("Aidoku/Resources/Translation/\(name).json"))
        }
        return urls.lazy.compactMap { try? Data(contentsOf: $0) }
            .compactMap { try? JSONDecoder().decode(T.self, from: $0) }.first(where: accept)
    }
}

/// Block/panel reading order for S4 (manga, comics, webtoon strips).
enum PipelineReadingDirection: String, Sendable, Codable, CaseIterable {
    case rightToLeft, leftToRight, topToBottom
}

/// A detected and (after S3) recognized text line.
struct PipelineLine: Sendable, Codable, Equatable {
    var polygon: [CGPoint]
    var bounds: CGRect
    var vertical: Bool
    var detectionScore: Float
    var text: String = ""
    var confidence: Float = 0
    /// The polygon before the S3 line-box refinement moved it (nil when unmoved): S8 sizes fonts on it.
    var measure: [CGPoint]? = nil
}

enum PipelineLayoutKind: String, Sendable, Codable {
    /// `weakBalloon`: a balloon scored below `balloonFloor` (down to `PipelineRFDETRModel.weakBalloonFloor`), read
    /// only by the S4b gate; every other stage matches `.balloon` and so never sees it.
    case text, sfx, balloon, frame, other, weakBalloon
}

/// A layout region from the RF-DETR detector, in page pixels.
struct PipelineLayoutRegion: Sendable, Codable, Equatable {
    var kind: PipelineLayoutKind
    var bounds: CGRect
    var score: Float

    /// Least balloon score S1 keeps and S2b/S4/S4b use.
    static var balloonFloor: Float { PipelineTuning.current.balloonFloor }
}

enum PipelineRole: String, Sendable, Codable {
    /// `narration`: captions/story text, painted like dialogue but left-aligned when horizontal.
    case dialogue, sfx, background, narration
}

struct PipelineRGB: Sendable, Codable, Equatable {
    var r: UInt8, g: UInt8, b: UInt8
}

/// Source lettering style used to paint the translation.
struct PipelineStyle: Sendable, Codable, Equatable {
    var fontPixels: CGFloat
    var bold: Bool
    var textColor: PipelineRGB
    var strokeColor: PipelineRGB?
    var strokeWidth: CGFloat
}

/// A paragraph/balloon unit: the translation request and paint unit.
struct PipelineBlock: Sendable, Codable, Equatable {
    var id: Int
    var lines: [PipelineLine]
    var bounds: CGRect
    var polygon: [CGPoint]
    var vertical: Bool
    var readingOrder: Int
    var sourceText: String
    /// Enclosing balloon interior, when one was detected.
    var balloon: CGRect?
    /// Clean half-width per raster row around the source centre (S4b), so S9 can widen
    /// the middle lines of a rounded balloon beyond its inscribed rectangle.
    var rows: PipelineRowSpans?
    /// The confident RF panel frame holding the block (S4b), which no box may cross.
    var panel: CGRect?
    var role: PipelineRole = .dialogue
    var translation: String?
    var style: PipelineStyle?
    /// `bounds` over the members' pre-refine polygons (`PipelineLine.measure`), when any moved: S8 font sizing.
    var measureBounds: CGRect? = nil
    /// The balloon (or narration box) holding the block, nil outside one: the RF-DETR balloon from S4, then the
    /// S4b gate's call with the side model's interior when that model runs. `balloon` is instead the lettering
    /// box every block gets, text outside balloons included.
    var detectedBalloon: CGRect? = nil
    /// S4b, gate-accepted text on a toned ground (white-edged lettering on mid-gray): `balloon` widened across to where
    /// the tone runs out in most rows, nil where that is not wider. S9 uses it only for a family held below its last step.
    var ground: CGRect? = nil
    /// S9 only: a single narration column on an all-narration page stays a vertical column (page 0099).
    var keepsColumn: Bool? = nil
    /// Ruby beside the source as "base=reading" (S4), sent to S5 as a pronunciation hint.
    var readings: [String]? = nil
}

/// Symmetric clean spans about `centre` (page x) for rows `top + i * step` (page px).
struct PipelineRowSpans: Sendable, Codable, Equatable {
    var top: CGFloat
    var step: CGFloat
    var centre: CGFloat
    var halfWidths: [CGFloat]

    var bottom: CGFloat { top + CGFloat(halfWidths.count) * step }

    /// The narrowest half-width over the rows that [y0, y1) touches; 0 outside the spans. A one-row notch
    /// under half as wide as both neighbours (a speck on the paper) reads as the narrower one (page 0379: one 58 px
    /// row among 145 px rows held a balloon's lines to 104 px).
    func halfWidth(_ y0: CGFloat, _ y1: CGFloat) -> CGFloat {
        guard step > 0, y0 >= top - 0.01, y1 <= bottom + 0.01, y1 > y0 else { return 0 }
        let first = max(0, Int(((y0 - top) / step).rounded(.down)))
        let last = min(halfWidths.count - 1, Int(((y1 - top) / step).rounded(.up)) - 1)
        guard first <= last else { return 0 }
        return (first...last).map { row in
            guard row > 0, row < halfWidths.count - 1 else { return halfWidths[row] }
            let side = min(halfWidths[row - 1], halfWidths[row + 1])
            return halfWidths[row] < 0.5 * side ? side : halfWidths[row]
        }.min() ?? 0
    }
}

/// Output of the layout stage for one block.
struct PipelinePlacedText: Sendable, Codable, Equatable {
    var blockID: Int
    var frame: CGRect
    var fontPixels: CGFloat
    var vertical: Bool
    var lines: [String]
    /// Source tilt in radians (clockwise, about the frame centre) of the unrotated `frame`; nil when upright.
    var angle: CGFloat?
    /// Line alignment chosen by the size cohort's majority (true = left); nil = by role.
    var leading: Bool?

    /// Painted area: the frame rotated by `angle`.
    var bounds: CGRect { PipelineRotation.bounds(frame, angle: angle ?? 0) }
}

/// Per-stage wall-clock milliseconds for one page.
struct PipelineTimings: Sendable, Codable, Equatable {
    var stages: [String: Double] = [:]
    mutating func record<T>(_ stage: String, _ body: () async throws -> T) async rethrows -> T {
        let start = DispatchTime.now().uptimeNanoseconds
        defer { stages[stage, default: 0] += Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 }
        return try await body()
    }
}

/// The complete result for one page.
/// The paint of a placed block as S10 draws it (after the legibility outline), in sRGB bytes and page px.
struct PipelinePaintRecord: Sendable, Codable, Equatable {
    var blockID: Int
    var fill: PipelineRGB
    var stroke: PipelineRGB?
    var strokeWidth: CGFloat
    /// The restored background sampled under the frame, which the legibility rule judged against.
    var background: PipelineRGB? = nil
}

struct PipelinePageResult: Sendable {
    var pageID: String
    var blocks: [PipelineBlock]
    var placed: [PipelinePlacedText]
    var output: CGImage?
    var timings: PipelineTimings
    var failure: String?
    /// Restored pixels of the erased regions before S10 (`PipelineHooks.capturesBackground`).
    var background: [PipelineBackgroundPatch]?
    /// What S10 painted each placed block with (`PipelineHooks.capturesPaint`).
    var paints: [PipelinePaintRecord]?
}
