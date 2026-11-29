import Foundation

/// App-settings entry points of the source-language filter (the rules themselves take a SourcePolicy).
extension ReaderTranslationLanguageFilter {
    /// Nil preserves the all-language cache identity.
    static func identity(settings: ReaderTranslationSettings) -> [String]? {
        var language = languageIdentity(settings: settings)
        if settings.usesOCRLanguagePolicy {
            language = ["ocr-source-manga-v5-ja-zh-en-short-latin"] + (language ?? [])
        }
        if settings.filterBackgroundWithLLM { language = (language ?? []) + [TranslationHTTPCodec.backgroundPolicy] }
        if settings.filterSFXWithLLM { language = (language ?? []) + [TranslationHTTPCodec.sfxPolicy] }
        return language
    }

    private static func languageIdentity(settings: ReaderTranslationSettings) -> [String]? {
        let source = canonical(settings.sourceLanguage)
        if source == "auto" {
            let languages = normalized(settings.translationSourceLanguages)
            return languages.isEmpty ? nil : ["source-filter-v3-excluded-source-ownership", "auto"] + languages
        }
        guard AutomaticSourceLanguageDetector.automaticallyClassifiableLanguageCodes.contains(source) else { return nil }
        return ["source-filter-v3-excluded-source-ownership", "fixed", source]
    }

    static func apply(_ regions: [ReaderTranslationRegion], settings: ReaderTranslationSettings) -> [ReaderTranslationRegion] {
        regions.filter { allowsSource($0.source, settings: settings) }
    }

    static func allowsSource(_ text: String, settings: ReaderTranslationSettings) -> Bool {
        allowsSource(text, policy: settings.sourcePolicy)
    }

    /// The legacy rule, plus Han-only text (which NaturalLanguage cannot split
    /// between Japanese and Chinese) whenever any Han-script language is allowed.
    static func allowsPipelineSource(_ text: String, settings: ReaderTranslationSettings) -> Bool {
        allowsPipelineSource(text, policy: settings.sourcePolicy)
    }

    /// Filtered-out lettering keeps its source text; only eligible IDs receive provider text.
    static func preservingExcludedSource(
        original: [ReaderTranslationRegion], translated: [ReaderTranslationRegion], eligibleIDs: Set<String>
    ) -> [ReaderTranslationRegion] {
        let completed = Dictionary(translated.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return original.map { source in
            if eligibleIDs.contains(source.id) { return completed[source.id] ?? source }
            var kept = source
            kept.translation = source.source
            kept.translationReuseIdentity = nil
            return kept
        }
    }
}

extension ReaderTranslationSettings {
    var sourcePolicy: ReaderTranslationLanguageFilter.SourcePolicy {
        .init(sourceLanguage: sourceLanguage, sourceLanguages: translationSourceLanguages,
              targetLanguage: targetLanguage, usesOCRLanguagePolicy: usesOCRLanguagePolicy)
    }
}
