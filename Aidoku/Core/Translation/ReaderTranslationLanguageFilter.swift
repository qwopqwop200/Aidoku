import Foundation
import NaturalLanguage

/// Apply the source-language policy before provider requests; excluded text keeps its source.
/// App-settings entry points live in ReaderTranslationLanguageFilter+Settings.swift.
enum ReaderTranslationLanguageFilter {
    private static func isKana(_ scalar: Unicode.Scalar) -> Bool {
        (0x3040...0x30FF).contains(scalar.value) || (0xFF66...0xFF9D).contains(scalar.value)
    }

    private static func isHangul(_ scalar: Unicode.Scalar) -> Bool {
        (0xAC00...0xD7A3).contains(scalar.value) || (0x1100...0x11FF).contains(scalar.value) || (0x3130...0x318F).contains(scalar.value)
    }

    private static func isHan(_ scalar: Unicode.Scalar) -> Bool {
        (0x3400...0x9FFF).contains(scalar.value) || (0x20000...0x323AF).contains(scalar.value)
    }

    /// A Japanese sentence re-punctuated by the provider is not a Korean translation (`PipelineReplyText`).
    static func isUntranslatedJapaneseReply(source: String, translation: String, target: String) -> Bool {
        PipelineReplyText.isUntranslatedJapaneseReply(source: source, translation: translation, target: canonical(target))
    }

    /// Completed-provider check; classifier-preserved effects keep their existing policy.
    static func containsWrongLanguage(_ translations: [RemoteTranslatedSegment], request: RemoteTranslationRequest) -> Bool {
        let sources = Dictionary(request.segments.map { ($0.id, $0.text) }, uniquingKeysWith: { first, _ in first })
        return translations.contains { segment in
            guard segment.isSFX != true, let source = sources[segment.id] else { return false }
            let displayedText = TranslationHTTPCodec.decodingLeakedEscapes(in: segment.text, source: source)
            return isUntranslatedJapaneseReply(source: source, translation: displayedText, target: request.targetLanguage)
        }
    }

    /// Only skip confident, unmixed text. Short Latin tags and romanized titles remain eligible.
    static func isAlreadyTargetLanguage(_ text: String, target: String) -> Bool {
        let letters = text.unicodeScalars.filter { $0.properties.isAlphabetic }
        guard !letters.isEmpty else { return false }
        let language = canonical(target)
        if language == "ko" { return letters.allSatisfy(isHangul) }
        if letters.contains(where: isHangul) { return false }
        if language == "ja" {
            return letters.contains(where: isKana) && letters.allSatisfy { isKana($0) || isHan($0) }
        }
        if language == "zh" || language == "zh-Hant" {
            return letters.allSatisfy(isHan) && AutomaticSourceLanguageDetector.detect(text) == language
        }
        guard letters.count >= 20, !letters.contains(where: isHan), !letters.contains(where: isKana) else { return false }
        let key = TargetLanguageKey(text: text, language: language)
        if case let .some(.some(cached)) = targetLanguageCache.value(for: key) { return cached }
        let result = isConfidentlyUnmixed(text, language: language)
        targetLanguageCache.insert(result, for: key)
        return result
    }

    private struct TargetLanguageKey: Hashable {
        let text: String
        let language: String
    }

    /// The same text is rechecked (pipeline paint prediction and request; metadata lookup and `apply`).
    private static let targetLanguageCache = LanguageDetectionLRUCache<TargetLanguageKey, Bool>(capacity: 512)

    private static func isConfidentlyUnmixed(_ text: String, language: String) -> Bool {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let best = recognizer.languageHypotheses(withMaximum: 2).max(by: { $0.value < $1.value }),
              best.key.rawValue == language, best.value >= 0.95 else { return false }
        // A confident foreign word is evidence of mixed-language metadata.
        for word in text.split(whereSeparator: { $0.isWhitespace || $0.isPunctuation }) where word.count >= 4 {
            recognizer.reset()
            recognizer.processString(String(word))
            if let wordLanguage = recognizer.languageHypotheses(withMaximum: 1).first,
               wordLanguage.value >= 0.9, wordLanguage.key.rawValue != language { return false }
        }
        return true
    }

    static func canonical(_ code: String) -> String { code == "zh-Hans" ? "zh" : code }

    static func normalized(_ codes: [String]) -> [String] { Set(codes.map(canonical)).sorted() }

    /// Shorter Latin-only text is translated whatever its detected language (NaturalLanguage misnames
    /// short English and romanized lines); the middle of the 10-30 plateau on the GT pages.
    static let shortLatinLetters = 20

    private static func isLatin(_ scalar: Unicode.Scalar) -> Bool {
        (0x41...0x5A).contains(scalar.value) || (0x61...0x7A).contains(scalar.value) || (0xC0...0x24F).contains(scalar.value)
    }

    /// Classify against the complete language set, not just the model's list.
    static func allowsModelSource(_ text: String) -> Bool {
        if isLanguageNeutralSymbols(text) { return true }
        let letters = text.unicodeScalars.filter { $0.properties.isAlphabetic }
        if let detected = AutomaticSourceLanguageDetector.detect(text) {
            if IPhoneOCRSettings.translatedSourceLanguageCodes.contains(detected) { return true }
            return letters.count < shortLatinLetters && letters.allSatisfy(isLatin)
        }
        // Unclassifiable short text: keep scripts the recognizer can spell (not Hangul/Cyrillic).
        return !letters.isEmpty && letters.allSatisfy { isKana($0) || isHan($0) || isLatin($0) }
    }

    /// Punctuation and symbols have no source language to reject.
    static func isLanguageNeutralSymbols(_ text: String) -> Bool {
        let scalars = text.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars
        return !scalars.isEmpty && scalars.allSatisfy {
            CharacterSet.punctuationCharacters.contains($0) || CharacterSet.symbols.contains($0) ||
                CharacterSet.whitespacesAndNewlines.contains($0)
        }
    }

    /// The settings the source-language rule reads; the batch host builds one without app settings.
    struct SourcePolicy: Sendable {
        var sourceLanguage: String
        var sourceLanguages: [String] = []
        var targetLanguage: String
        var usesOCRLanguagePolicy = true
    }

    /// The per-text rule of `apply`.
    static func allowsSource(_ text: String, policy: SourcePolicy) -> Bool {
        let source = canonical(policy.sourceLanguage)
        let languages = normalized(policy.sourceLanguages)
        return isLanguageNeutralSymbols(text) ||
            ((!policy.usesOCRLanguagePolicy || allowsModelSource(text)) &&
            !isAlreadyTargetLanguage(text, target: policy.targetLanguage) &&
            AutomaticSourceLanguageDetector.allowsOCRText(text, configuredSourceLanguage: source, automaticLanguageFilter: languages))
    }

    /// Cache identity of `allowsPipelineSource` (manga recognizer, shared-Han recall).
    static let pipelineSourcePolicy = "v2-source-filter-v3-manga-latin-shared-han"

    /// The legacy rule, plus Han-only text (which NaturalLanguage cannot split
    /// between Japanese and Chinese) whenever any Han-script language is allowed.
    static func allowsPipelineSource(_ text: String, policy: SourcePolicy) -> Bool {
        if allowsSource(text, policy: policy) { return true }
        let letters = text.unicodeScalars.filter { $0.properties.isAlphabetic }
        guard !letters.isEmpty, letters.allSatisfy({ isHan($0) || (0xF900...0xFAFF).contains($0.value) }) else { return false }
        let source = canonical(policy.sourceLanguage)
        let allowed = source == "auto" ? normalized(policy.sourceLanguages) : [source]
        let hanLanguages: Set<String> = ["ja", "zh", "zh-Hant"]
        return (allowed.isEmpty || allowed.contains(where: hanLanguages.contains)) &&
            !isAlreadyTargetLanguage(text, target: policy.targetLanguage)
    }


}
