import CoreGraphics
import Foundation

// S5: one provider request per page (blocks in reading order, chunked above the 64-segment
// limit) through RemoteTranslationClient; replay fills translations from a saved run.

@available(iOS 18.0, macOS 15.0, *)
enum PipelineTranslation {
    /// Request segment ID; the "v2-" spelling is kept so saved runs and cached replies still match.
    static func segmentID(_ block: PipelineBlock) -> String { "v2-block-\(block.id)" }

    /// Blocks sent to the provider: non-empty source and not background text.
    static func translatable(_ blocks: [PipelineBlock]) -> [PipelineBlock] {
        blocks.filter { $0.role != .background && !$0.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.readingOrder < $1.readingOrder }
    }

    static func requests(for blocks: [PipelineBlock], pageSize: CGSize, sourceLanguage: String, targetLanguage: String,
                         imageJPEG: Data?, glossary: PipelineGlossary? = nil) -> [RemoteTranslationRequest] {
        let segments = translatable(blocks).map { block in
            RemoteTranslationSegment(id: segmentID(block), text: block.sourceText,
                bounds: normalizedBounds(block.bounds, pageSize: pageSize),
                readings: block.readings)
        }
        // Over the cap, the page is split into equal requests (33 -> 17 + 16, not 32 + 1).
        let parts = (segments.count + RemoteTranslationRequest.maximumSegments - 1) / RemoteTranslationRequest.maximumSegments
        return (0..<parts).map { part in
            var request = RemoteTranslationRequest(sourceLanguage: sourceLanguage, targetLanguage: targetLanguage,
                segments: Array(segments[part * segments.count / parts..<(part + 1) * segments.count / parts]))
            request.imageJPEG = imageJPEG
            request.filtersSFX = true
            request.filtersBackground = true
            // The page-lettering contract (page roles, one call, no retries/fallbacks) needs the image.
            if imageJPEG != nil { request.translatesPageLettering = true }
            if let glossary, imageJPEG != nil {
                request.collectsTerms = true
                let names = glossary.page(request.segments.map(\.text))
                request.glossary = names.isEmpty ? nil : names.map { $0.source + "=" + $0.target }.joined(separator: "\n")
            }
            return request
        }
    }

    static func normalizedBounds(_ rect: CGRect, pageSize: CGSize) -> [Double] {
        guard pageSize.width > 0, pageSize.height > 0 else { return [0, 0, 0, 0] }
        let page = CGRect(origin: .zero, size: pageSize)
        let r = rect.intersection(page).isNull ? .zero : rect.intersection(page)
        return [Double(r.minX / pageSize.width), Double(r.minY / pageSize.height),
                Double(r.width / pageSize.width), Double(r.height / pageSize.height)]
    }

    /// Live translation; a missing reply leaves `translation` nil (source pixels are kept).
    static func translate(_ blocks: [PipelineBlock], pageSize: CGSize, client: any RemoteTranslating,
                          configuration: RemoteTranslationConfiguration, fallback: RemoteTranslationConfiguration? = nil,
                          sourceLanguage: String = "ja", targetLanguage: String = "ko", imageJPEG: Data? = nil,
                          glossary: PipelineGlossary? = nil,
                          execute: (@Sendable (@escaping @Sendable () async throws -> RemoteTranslationBatchResult) async throws -> RemoteTranslationBatchResult)? = nil,
                          retryDelay: (@Sendable (Error, Int) -> UInt64)? = nil,
                          terms: (@Sendable ([RemoteTranslationTerm]) -> Void)? = nil) async throws -> [PipelineBlock] {
        var texts: [String: RemoteTranslatedSegment] = [:], names: [RemoteTranslationTerm] = []
        try await withThrowingTaskGroup(of: RemoteTranslationBatchResult.self) { group in
            for request in requests(for: blocks, pageSize: pageSize, sourceLanguage: sourceLanguage,
                                    targetLanguage: targetLanguage, imageJPEG: imageJPEG, glossary: glossary) {
                group.addTask {
                    try await reply(request, client: client, configuration: configuration, fallback: fallback,
                                    execute: execute, retryDelay: retryDelay)
                }
            }
            for try await result in group {
                for segment in result.translations { texts[segment.id] = segment }
                names += result.terms
            }
        }
        if glossary != nil { terms?(read(names, blocks)) }
        return apply(blocks, targetLanguage: targetLanguage) { block in texts[segmentID(block)] }
    }

    /// Marks the names whose reading the page printed: a term overlapping a ruby base (園咲 in 園咲甘莉=そのさきあまり).
    static func read(_ names: [RemoteTranslationTerm], _ blocks: [PipelineBlock]) -> [RemoteTranslationTerm] {
        let bases = blocks.flatMap { $0.readings ?? [] }
            .compactMap { $0.split(separator: "=").first.map { PipelineGlossary.normalized(String($0)) } }
            .filter { $0.count >= 2 }
        guard !bases.isEmpty else { return names }
        return names.map { term in
            let source = PipelineGlossary.normalized(term.source)
            let read = source.count >= 2 && bases.contains { $0.contains(source) || source.contains($0) }
            return RemoteTranslationTerm(source: term.source, target: term.target, read: read)
        }
    }

    /// A page answer that is cut off at the output cap (a sampling loop) or otherwise unusable (broken
    /// JSON, wrong schema) gets one more call: the fallback model when set (also after a server or network
    /// failure), else another seed, since the same seed can repeat the fault. When either model sets a
    /// `retryCount`, each model retries up to its own limit before falling back or failing.
    static func reply(_ request: RemoteTranslationRequest, client: any RemoteTranslating,
                      configuration: RemoteTranslationConfiguration,
                      fallback: RemoteTranslationConfiguration? = nil,
                      execute: (@Sendable (@escaping @Sendable () async throws -> RemoteTranslationBatchResult) async throws -> RemoteTranslationBatchResult)? = nil,
                      retryDelay: (@Sendable (Error, Int) -> UInt64)? = nil) async throws -> RemoteTranslationBatchResult {
        func send(_ current: RemoteTranslationRequest, _ config: RemoteTranslationConfiguration) async throws -> RemoteTranslationBatchResult {
            if let execute {
                return try await execute { try await client.translate(current, configuration: config) }
            }
            return try await client.translate(current, configuration: config)
        }
        guard configuration.retryCount != nil || fallback?.retryCount != nil else {
            do {
                return try await send(request, configuration)
            } catch let error where fallback != nil && (RemoteTranslationError.isUnusableReply(error) || RemoteTranslationError.isServerOrNetworkFailure(error)) {
                try Task.checkCancellation()
                ReaderTranslationDiagnostics.record("api_fallback", count: request.segments.count)
                return try await send(request, fallback!)
            } catch where RemoteTranslationError.isUnusableReply(error) && request.samplingSeed == 0 {
                try Task.checkCancellation()
                var retry = request
                retry.samplingSeed = 1
                return try await send(retry, configuration)
            }
        }
        func attempt(_ config: RemoteTranslationConfiguration, maxRetries: (Error) -> Int) async throws -> RemoteTranslationBatchResult {
            var current = request
            var retryIndex = 0
            while true {
                do {
                    return try await send(current, config)
                } catch {
                    try Task.checkCancellation()
                    let isUnusable = RemoteTranslationError.isUnusableReply(error)
                    let isTransient = RemoteTranslationError.isServerOrNetworkFailure(error)
                    guard (isUnusable || isTransient), retryIndex < maxRetries(error) else { throw error }
                    current.samplingSeed &+= 1
                    if !isUnusable, let delay = retryDelay?(error, retryIndex), delay > 0 {
                        try await Task.sleep(nanoseconds: delay)
                    }
                    retryIndex += 1
                }
            }
        }
        let primaryRetries: (Error) -> Int = if let configured = configuration.retryCount {
            { _ in configured }
        } else {
            { error in fallback != nil ? 0 : (RemoteTranslationError.isUnusableReply(error) ? 1 : 0) }
        }
        do {
            return try await attempt(configuration, maxRetries: primaryRetries)
        } catch let error where fallback != nil && (RemoteTranslationError.isUnusableReply(error) || RemoteTranslationError.isServerOrNetworkFailure(error)) {
            try Task.checkCancellation()
            ReaderTranslationDiagnostics.record("api_fallback", count: request.segments.count)
            let fallbackConfig = fallback!
            let fallbackRetries: (Error) -> Int = if let configured = fallbackConfig.retryCount {
                { _ in configured }
            } else {
                { error in
                    if RemoteTranslationError.isUnusableReply(error) { return 1 }
                    if case .httpStatus(429, _)? = error as? RemoteTranslationError { return 3 }
                    return 2
                }
            }
            return try await attempt(fallbackConfig, maxRetries: fallbackRetries)
        }
    }

    static func apply(_ blocks: [PipelineBlock], targetLanguage: String = "ko",
                      lookup: (PipelineBlock) -> RemoteTranslatedSegment?) -> [PipelineBlock] {
        blocks.map { block in
            var output = block
            guard let segment = lookup(block) else { return output }
            // Legacy reply repair: JSON escapes leaked as literal text (backslash-n, backslash-u + hex) are decoded.
            let text = TranslationHTTPCodec.decodingLeakedEscapes(in: segment.text, source: block.sourceText)
            // A reply that repeats lettered source text, or is still Japanese prose without any
            // Hangul (legacy wrong-language rule), keeps the source pixels.
            guard !PipelineTranslationLengthCap.copiesSource(text, block.sourceText), segment.isSFX == true
                    || text.unicodeScalars.contains(where: PipelineReplyText.isHangul)
                    || !PipelineReplyText.isUntranslatedJapaneseReply(
                        source: block.sourceText, translation: text, target: targetLanguage) else {
                // Content-free quality counters: a rejected reply and a capped one.
                ReaderTranslationDiagnostics.record("reply_kept_source", count: text.count)
                return output
            }
            // Any target but Japanese: kana sound marks are source leftovers (Han-only Chinese replies included).
            let target = targetLanguage.lowercased()
            let cleaned = target == "ja" || target.hasPrefix("ja-") || target.hasPrefix("ja_") ? text : PipelineReplyText.droppingKanaMarks(text)
            output.translation = PipelineTranslationLengthCap.capped(cleaned, sourceText: block.sourceText)
            if output.translation != cleaned { ReaderTranslationDiagnostics.record("reply_capped", count: text.count) }
            if segment.isSFX == true || segment.textRole == .sfx { output.role = .sfx }
            if segment.textRole == .narration || segment.textRole == .storyText { output.role = .narration }
            // A provider "error" (misread art, noise) keeps its source pixels like background text.
            if segment.textRole == .background || segment.textRole == .error { output.role = .background }
            return output
        }
    }
}

/// Legacy provider-reply text rules (ReaderTranslationLanguageFilter), for target "ko".
enum PipelineReplyText {
    static func isKana(_ scalar: Unicode.Scalar) -> Bool {
        (0x3040...0x30FF).contains(scalar.value) || (0xFF66...0xFF9D).contains(scalar.value)
    }

    /// Kana or CJK ideographs (unified and extension A).
    static func isJapanese(_ scalar: Unicode.Scalar) -> Bool { isKana(scalar) || (0x3400...0x9FFF).contains(scalar.value) }

    /// Drops a source sound mark left in a reply ("못 참겠어…っ", "done…っと", "不行…っ"): a kana run that opens on a
    /// small kana with at most one more kana, not next to other kana or a kanji (言っ); longer kana (a quoted term)
    /// and the counter ヶ/ヵ (3ヶ月, 霞ヶ関) stay.
    static func droppingKanaMarks(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isKana) else { return text }
        return text.replacingOccurrences(
            of: "(?<![\\u3040-\\u30FF\\u3400-\\u9FFF])[ぁぃぅぇぉっゃゅょゎァィゥェォッャュョヮ]+[\\u3040-\\u30FF]?(?![\\u3040-\\u30FF])",
            with: "", options: .regularExpression)
    }

    static func isHangul(_ scalar: Unicode.Scalar) -> Bool {
        (0xAC00...0xD7A3).contains(scalar.value) || (0x1100...0x11FF).contains(scalar.value) || (0x3130...0x318F).contains(scalar.value)
    }

    /// A Japanese sentence re-punctuated by the provider is not a Korean translation; exact
    /// copies (SFX/background preservation), short names and quoted terms are not rejected.
    static func isUntranslatedJapaneseReply(source: String, translation: String, target: String) -> Bool {
        guard target == "ko", source.trimmingCharacters(in: .whitespacesAndNewlines) !=
                translation.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        if containsCopiedJapaneseClause(source: source, translation: translation) { return true }
        let letters = translation.unicodeScalars.filter { $0.properties.isAlphabetic }
        guard letters.count >= 20, letters.filter(isKana).count >= 2,
              source.unicodeScalars.filter(isKana).count >= 2 else { return false }
        return !letters.contains(where: isHangul)
    }

    /// A long source-matching run with hiragana grammar is a copied clause, even beside Korean.
    private static func containsCopiedJapaneseClause(source: String, translation: String) -> Bool {
        func normalized(_ text: String) -> String {
            String(String.UnicodeScalarView(text.unicodeScalars.filter(isJapanese)))
        }
        let sourceLetters = normalized(source)
        func copiedClause(_ run: String) -> Bool {
            let text = run.trimmingCharacters(in: .whitespacesAndNewlines)
            for (opening, closing) in [("「", "」"), ("『", "』"), ("\"", "\""), ("“", "”")] {
                if text.hasPrefix(opening), text.hasSuffix(closing) { return false }
            }
            let letters = normalized(text)
            let hiragana = letters.unicodeScalars.filter { (0x3041...0x3096).contains($0.value) }.count
            return letters.count >= 10 && hiragana >= 5 && sourceLetters.contains(letters)
        }
        var run = ""
        for scalar in translation.unicodeScalars {
            if isJapanese(scalar) || CharacterSet.whitespacesAndNewlines.contains(scalar) ||
                CharacterSet.punctuationCharacters.contains(scalar) {
                run.unicodeScalars.append(scalar)
            } else {
                if copiedClause(run) { return true }
                run = ""
            }
        }
        return copiedClause(run)
    }
}

/// Per-block bound on translation text relative to its source, so a runaway reply (the codec
/// allows 512 KiB per segment) never reaches S9/S10 or the caches; real dialogue stays far below.
enum PipelineTranslationLengthCap {
    /// Allowance for any block, even one with very short or empty source text.
    static let minimumCharacters = 256
    /// Translated characters allowed per source character.
    static let charactersPerSourceCharacter = 8
    /// Hard ceiling regardless of source length.
    static let maximumCharacters = 4096

    /// Maximum translation length, in Characters (grapheme clusters).
    static func limit(sourceText: String) -> Int {
        // Counting stops at the source length that reaches the ceiling.
        let ceilingSource = maximumCharacters / charactersPerSourceCharacter
        let sourceCount = sourceText.utf8.count <= ceilingSource ? sourceText.count
            : sourceText.prefix(ceilingSource).count
        return min(maximumCharacters, max(minimumCharacters, sourceCount * charactersPerSourceCharacter))
    }

    /// Whether `translation` equals `source` (ignoring whitespace) and the source has letters;
    /// punctuation-only sources ("……", "!?") still paint.
    static func copiesSource(_ translation: String, _ source: String) -> Bool {
        let a = PipelineTranslationReplay.normalized(translation), b = PipelineTranslationReplay.normalized(source)
        return !a.isEmpty && a == b && b.contains { $0.isLetter }
    }

    /// `translation` unchanged when within the limit, else its first `limit`
    /// grapheme clusters (never splitting a Character).
    static func capped(_ translation: String, sourceText: String) -> String {
        let limit = limit(sourceText: sourceText)
        // UTF-8 length bounds the Character count, so short text skips any walk.
        guard translation.utf8.count > limit else { return translation }
        let end = translation.index(translation.startIndex, offsetBy: limit, limitedBy: translation.endIndex)
        guard let end, end < translation.endIndex else { return translation }
        return String(translation[..<end])
    }
}

/// Saved legacy translations for LLM-free evaluation: `<root>/page-index.json` maps page id ->
/// {dir}, whose `final.json` has the regions and `NNN-translation-result.json` the provider roles.
struct PipelineTranslationReplay: Sendable {
    struct Entry: Sendable, Codable, Equatable {
        var id: String
        var source: String
        var rect: CGRect
        var translation: String?
        var role: String?
    }

    /// Page id -> legacy page directory, from `<root>/page-index.json`.
    let directories: [String: URL]

    init(root: URL) throws {
        let data = try Data(contentsOf: root.appendingPathComponent("page-index.json"))
        let index = (try JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        directories = index.compactMapValues { record in
            ((record as? [String: Any])?["dir"] as? String).map { URL(fileURLWithPath: $0) }
        }
    }

    /// Entries in page pixels for one page, or nil when the page was not saved.
    func entries(pageID: String) -> [Entry]? {
        directories[pageID].flatMap(Self.load(directory:))
    }

    static func load(directory: URL) -> [Entry]? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("final.json")),
              let final = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let regions = final["regions"] as? [[String: Any]] else { return nil }
        let width = (final["width"] as? Double) ?? 1, height = (final["height"] as? Double) ?? 1
        var roles: [String: String] = [:]
        // The stage number in the result file name varies between runs (037-, 040-, ...).
        let resultName = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasSuffix("-translation-result.json") }.sorted().last ?? "040-translation-result.json"
        if let resultData = try? Data(contentsOf: directory.appendingPathComponent(resultName)),
           let result = (try? JSONSerialization.jsonObject(with: resultData)) as? [String: Any],
           let value = result["value"] as? [String: Any], let items = value["translations"] as? [[String: Any]] {
            for item in items {
                if let id = item["id"] as? String, let role = item["textRole"] as? String { roles[id] = role }
            }
        }
        return regions.compactMap { region in
            guard let rect = region["rect"] as? [String: Double], let source = region["source"] as? String else { return nil }
            let id = region["id"] as? String ?? ""
            let frame = CGRect(x: (rect["x"] ?? 0) * width, y: (rect["y"] ?? 0) * height,
                               width: (rect["width"] ?? 0) * width, height: (rect["height"] ?? 0) * height)
            return Entry(id: id, source: source, rect: frame, translation: region["translation"] as? String, role: roles[id])
        }
    }

    static func normalized(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.map(Character.init))
    }

    /// Fills translations, each legacy region used at most once:
    /// 1. exact normalized source text;
    /// 2. legacy regions lying mostly (>= 50%) inside the block's line union, joined in legacy order;
    /// 3. a block lying mostly (>= 60%) inside one unused legacy region (the pipeline split a legacy unit:
    ///    the translation goes to the block with the largest overlap);
    /// 4. source-text similarity >= 0.5 (character LCS ratio) with a nearby unused region.
    /// Unmatched blocks keep `translation == nil`.
    static func apply(_ entries: [Entry], to blocks: [PipelineBlock]) -> [PipelineBlock] {
        match(entries, to: blocks).blocks
    }

    /// `apply` plus the indices of the legacy entries that were used.
    static func match(_ entries: [Entry], to blocks: [PipelineBlock]) -> (blocks: [PipelineBlock], used: Set<Int>) {
        var used = Set<Int>()
        var output = blocks
        var byText: [String: [Int]] = [:]
        for (index, entry) in entries.enumerated() { byText[normalized(entry.source), default: []].append(index) }
        for i in output.indices {
            let key = normalized(output[i].sourceText)
            guard !key.isEmpty, let match = byText[key]?.first(where: { !used.contains($0) }) else { continue }
            used.insert(match)
            fill(&output[i], with: [entries[match]])
        }
        let areas = output.map(lineUnion)
        func area(_ r: CGRect) -> CGFloat { r.isNull ? 0 : r.width * r.height }
        func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat { area(a.intersection(b)) }
        // A legacy region whose text reads clearly as another overlapping block's (a big art box now split off
        // the speech it was grouped with) is left to that block.
        let sources = output.map { normalized($0.sourceText) }
        func readsElsewhere(_ index: Int, _ i: Int) -> Bool {
            let text = normalized(entries[index].source), own = similarity(sources[i], text)
            return output.indices.contains { j in
                j != i && output[j].translation == nil && overlap(entries[index].rect, areas[j]) > 0
                    && similarity(sources[j], text) >= max(0.5, own + 0.2)
            }
        }
        for i in output.indices where output[i].translation == nil {
            let matches = entries.indices.filter { index in
                !used.contains(index) && area(entries[index].rect) > 0
                    && overlap(entries[index].rect, areas[i]) >= 0.5 * area(entries[index].rect) && !readsElsewhere(index, i)
            }
            guard !matches.isEmpty else { continue }
            used.formUnion(matches)
            fill(&output[i], with: matches.map { entries[$0] })
        }
        for index in entries.indices where !used.contains(index) {
            let rect = entries[index].rect
            let candidates = output.indices.filter { i in
                output[i].translation == nil && area(areas[i]) > 0 && overlap(rect, areas[i]) >= 0.6 * area(areas[i])
            }
            // The block that reads as the region's text (similarity >= 0.5) first, then the largest overlap.
            let text = normalized(entries[index].source)
            func rank(_ i: Int) -> (CGFloat, CGFloat) {
                let score = similarity(sources[i], text)
                return (score >= 0.5 ? CGFloat(score) : 0, overlap(rect, areas[i]))
            }
            guard let best = candidates.max(by: { rank($0) < rank($1) }) else { continue }
            used.insert(index)
            fill(&output[best], with: [entries[index]])
        }
        for i in output.indices where output[i].translation == nil {
            let source = normalized(output[i].sourceText)
            guard !source.isEmpty else { continue }
            let reach = max(areas[i].width, areas[i].height) * 2
            let scored = entries.indices.filter { !used.contains($0) }.compactMap { index -> (Int, Double)? in
                let r = entries[index].rect
                guard hypot(r.midX - areas[i].midX, r.midY - areas[i].midY) <= reach + max(r.width, r.height) else { return nil }
                return (index, similarity(source, normalized(entries[index].source)))
            }
            guard let best = scored.max(by: { $0.1 < $1.1 }), best.1 >= 0.5 else { continue }
            used.insert(best.0)
            fill(&output[i], with: [entries[best.0]])
        }
        return (output, used)
    }

    static func lineUnion(_ block: PipelineBlock) -> CGRect {
        let union = block.lines.reduce(CGRect.null) { $0.union($1.bounds) }
        return union.isNull ? block.bounds : union
    }

    /// 2 * LCS / (|a| + |b|) over characters.
    static func similarity(_ a: String, _ b: String) -> Double {
        let x = Array(a), y = Array(b)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        var previous = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            var current = [Int](repeating: 0, count: y.count + 1)
            for j in 1...y.count {
                current[j] = x[i - 1] == y[j - 1] ? previous[j - 1] + 1 : max(previous[j], current[j - 1])
            }
            previous = current
        }
        return 2 * Double(previous[y.count]) / Double(x.count + y.count)
    }

    private static func fill(_ block: inout PipelineBlock, with entries: [Entry]) {
        let texts = entries.compactMap(\.translation).filter { !$0.isEmpty }
        if !texts.isEmpty { block.translation = texts.joined(separator: " ") }
        if entries.allSatisfy({ $0.role == "sfx" }) { block.role = .sfx }
        if entries.allSatisfy({ $0.role == "narration" || $0.role == "story_text" }) { block.role = .narration }
        if entries.allSatisfy({ $0.role == "background" || $0.role == "error" }) { block.role = .background }
        if let translation = block.translation, PipelineTranslationLengthCap.copiesSource(translation, block.sourceText) {
            block.translation = nil
        }
    }
}
