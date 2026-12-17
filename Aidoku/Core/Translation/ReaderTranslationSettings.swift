import CryptoKit
import Foundation

// The one provider (stored as `custom`); new users start on the OpenAI URL and pick a model.
struct ReaderCustomTranslationSettings: Equatable, Codable, Sendable {
    static let openAIBaseURL = "https://api.openai.com/v1"
    var baseURL = Self.openAIBaseURL
    var model = ""
    var apiProtocol: RemoteTranslationProtocol = .responses
    var reasoningEffort: OpenAIReasoningEffort = .none
    /// Model asked once when the primary reply is unusable or the request fails; nil/empty = none.
    var fallbackModel: String?
    /// Server of the fallback model; nil/empty = the primary server and key.
    var fallbackBaseURL: String?
    /// Sampling and extra request options of the primary and the fallback model; nil = defaults.
    var options: ReaderTranslationRequestOptions?
    var fallbackOptions: ReaderTranslationRequestOptions?
    /// Fallback reasoning effort; nil = the model's own default (some models refuse a disabled setting).
    var fallbackReasoningEffort: OpenAIReasoningEffort?
    /// Fallback API format; nil = the primary's.
    var fallbackAPIProtocol: RemoteTranslationProtocol?
}

/// Request options any OpenAI-compatible server may take; nil/blank = the app default.
struct ReaderTranslationRequestOptions: Equatable, Codable, Sendable {
    static let defaultPrimaryRetryCount = 0
    static let defaultFallbackRetryCount = 0

    var temperature: Double?
    var topP: Double?
    var maxOutputTokens: Int?
    var topK: Int?
    var minP: Double?
    var frequencyPenalty: Double?
    var presencePenalty: Double?
    var repetitionPenalty: Double?
    /// Seconds; nil = automatic (longer when reasoning).
    var timeout: Double?
    /// Extra attempts after a failed or unusable reply; nil = automatic.
    var retryCount: Int?
    /// "Name: value" per line.
    var extraHeaders: String?
    /// A JSON object merged into the request body (null removes a key).
    var extraBody: String?

    func apply(to configuration: inout RemoteTranslationConfiguration) {
        configuration.temperature = temperature
        configuration.topP = topP
        configuration.maxOutputTokens = maxOutputTokens
        configuration.topK = topK
        configuration.minP = minP
        configuration.frequencyPenalty = frequencyPenalty
        configuration.presencePenalty = presencePenalty
        configuration.repetitionPenalty = repetitionPenalty
        if let timeout { configuration.timeout = timeout }
        if let retryCount { configuration.retryCount = retryCount }
        configuration.extraHeaders = (extraHeaders ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        configuration.extraBody = (extraBody ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct ReaderTranslationSettings: Equatable, Sendable {
    static let keyPrefix = "Reader.translation."
    static let credentialAccount = "openai"
    static let changed = Notification.Name("Reader.translation.changed")

    var provider: RemoteTranslationProvider { RemoteTranslationProvider(baseURL: custom.baseURL) }
    /// "Pages" in What to Translate: reader pages are translated (and pre-translated) at all.
    var translatePages = true
    /// The reader button: translated or original pages on screen; translation continues either way.
    var showsTranslation = true
    var automaticallyTranslate: Bool { translatePages && showsTranslation }
    var shouldProcessReaderPages: Bool { translatePages }

    /// Whether a work in `language` (the chapter's, else the source's; BCP 47) needs translating: false only when
    /// its language and likely script match the target (ko-KR for ko; zh-Hant is not zh). Unknown languages translate.
    func translatesWork(language: String?) -> Bool {
        guard let language, !language.isEmpty else { return true }
        func subtags(_ code: String) -> (language: String?, script: String?) {
            let likely = Locale.Language(identifier: Locale.Language(identifier: code).maximalIdentifier)
            return (likely.languageCode?.identifier, likely.script?.identifier)
        }
        let work = subtags(language), target = subtags(targetLanguage)
        guard let code = work.language, code == target.language else { return true }
        return work.script != nil && target.script != nil && work.script != target.script
    }
    // Internal; metadata translation overrides these in TitleTranslation.
    var includePageImage = true
    var filterBackgroundWithLLM = true
    var filterSFXWithLLM = true
    var translateMangaTitles = false
    var translateChapterTitles = false
    var translateAuthors = false
    var translateSourceLabels = false
    var translateLargeFilterOptions = false
    var translateMangaTags = false
    var translateMangaDescriptions = false
    var custom = ReaderCustomTranslationSettings()
    var model: String {
        get { custom.model }
        set { custom.model = newValue }
    }
    var reasoningEffort: OpenAIReasoningEffort {
        get { custom.reasoningEffort }
        set { custom.reasoningEffort = newValue }
    }
    var selectedCredentialAccount: String {
        provider == .openAI ? Self.credentialAccount : Self.customCredentialAccount(custom.baseURL)
    }

    // Bind each custom key to the exact configured URL, so servers never share a key.
    private static func customCredentialAccount(_ baseURL: String) -> String {
        let address = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(address.utf8)).map { String(format: "%02x", $0) }.joined()
        return "custom-" + digest
    }
    var targetLanguage = "ko"
    var sourceLanguage = "auto"
    var translationSourceLanguages: [String] = []
    // Metadata has no OCR model and must retain its independent language choices.
    var usesOCRLanguagePolicy = true

    /// Transient chapter direction from the reader; the pipeline orders blocks and panels by it.
    var readingDirection: PipelineReadingDirection = .rightToLeft
    /// The reader's series (source and manga key) for its name glossary; never saved or part of a cache key.
    var glossaryKey: String?
    var overlay = IPhoneOverlaySettings(
        visible: true, mode: .translateOnly, colorMode: .white, opacity: 0.84,
        textPlacement: .replace, subtitlePosition: .bottom, subtitleMaxLines: 2, subtitleContextSentences: 0
    )
    var maximumConcurrentRequests = 16
    // Internal context for metadata translation; never loaded from user preferences.
    var metadataInstructions = ""
    var credentialGeneration: UInt64 = 0
    var cacheLimitBytes: Int64 = ReaderTranslationDiskCache.defaultBytes
    /// Retired preference keys (including the source-language choices): ignored on load, removed on save.
    static let retiredKeys = ["Reader.translationPipelineV2", keyPrefix + "authorSourceLanguages",
        keyPrefix + "sourceLabelSourceLanguages", keyPrefix + "mangaTagSourceLanguages",
        keyPrefix + "mangaDescriptionSourceLanguages", keyPrefix + "mangaTitleSourceLanguages",
        keyPrefix + "chapterTitleSourceLanguages", keyPrefix + "ocr", keyPrefix + "modelTier",
        keyPrefix + "includePageImage", keyPrefix + "filterSFXWithLLM", keyPrefix + "filterBackgroundWithLLM",
        keyPrefix + "pretranslationLimit", keyPrefix + "background", keyPrefix + "sourceLanguage",
        keyPrefix + "translationSourceLanguages"] + legacyOpenAIKeys
    /// The retired picker's OpenAI-only model and reasoning effort.
    static let legacyOpenAIKeys = [keyPrefix + "model", keyPrefix + "reasoningEffort"]

    init(
        defaults: UserDefaults = .standard,
        credentialStore: (any TranslationCredentialManaging)? = nil
    ) {
        Self.migrateProvider(defaults, credentialStore: credentialStore)
        Self.migrateRouting(defaults)
        showsTranslation = defaults.object(forKey: Self.keyPrefix + "automatic") as? Bool ?? showsTranslation
        if let pages = defaults.object(forKey: Self.keyPrefix + "pages") as? Bool {
            translatePages = pages
        } else {
            // Former "automatic" / "translate while showing originals" switches.
            translatePages = showsTranslation || defaults.bool(forKey: Self.keyPrefix + "background")
            if !translatePages { showsTranslation = true }
        }
        for (path, key) in TitleTranslationKind.allCases.map(\.setting) { self[keyPath: path] = defaults.bool(forKey: Self.keyPrefix + key) }
        translateLargeFilterOptions = defaults.bool(forKey: Self.keyPrefix + "largeFilterOptions")
        if let data = defaults.data(forKey: Self.keyPrefix + "custom"),
           let value = try? JSONDecoder().decode(ReaderCustomTranslationSettings.self, from: data) { custom = value }
        targetLanguage = defaults.string(forKey: Self.keyPrefix + "targetLanguage") ?? targetLanguage
        if let data = defaults.data(forKey: Self.keyPrefix + "overlay"),
           let value = try? JSONDecoder().decode(IPhoneOverlaySettings.self, from: data) { overlay = value }
        overlay.enforceSourceReplacement()
        maximumConcurrentRequests = defaults.object(forKey: Self.keyPrefix + "concurrency") as? Int ?? maximumConcurrentRequests
        credentialGeneration = Self.savedGeneration(defaults)
        if let value = defaults.object(forKey: Self.keyPrefix + "cacheLimitBytes") as? NSNumber,
           ReaderTranslationDiskCache.limitChoices.contains(value.int64Value) { cacheLimitBytes = value.int64Value }
    }

    /// One-time fold of the retired OpenAI/custom picker into the single provider ("custom"; its JSON
    /// is authoritative). The key of a custom api.openai.com URL moves to the "openai" account.
    private static func migrateProvider(_ defaults: UserDefaults, credentialStore: (any TranslationCredentialManaging)?) {
        let custom = RemoteTranslationProvider.custom.rawValue
        let provider = defaults.string(forKey: keyPrefix + "provider")
        if provider == custom {
            guard defaults.object(forKey: keyPrefix + "model") != nil else { return }
            let saved = defaults.data(forKey: keyPrefix + "custom")
                .flatMap { try? JSONDecoder().decode(ReaderCustomTranslationSettings.self, from: $0) }
            if let saved, RemoteTranslationProvider(baseURL: saved.baseURL) == .openAI {
                let keys = credentialStore ?? KeychainTranslationCredentialStore()
                let legacyAccount = customCredentialAccount(saved.baseURL)
                if let secret = try? keys.secret(for: legacyAccount), (try? keys.secret(for: credentialAccount)) != secret {
                    // Retry on the next launch rather than losing the key.
                    guard (try? keys.save(secret, for: credentialAccount)) != nil else { return }
                    defaults.set(Int(clamping: savedGeneration(defaults) &+ 1), forKey: keyPrefix + "credentialGeneration")
                }
                try? keys.deleteSecret(for: legacyAccount)
            }
        } else {
            var settings = ReaderCustomTranslationSettings()
            settings.model = defaults.string(forKey: keyPrefix + "model") ?? settings.model
            settings.reasoningEffort = defaults.string(forKey: keyPrefix + "reasoningEffort")
                .flatMap(OpenAIReasoningEffort.init(rawValue:)) ?? settings.reasoningEffort
            guard let data = try? JSONEncoder().encode(settings) else { return }
            defaults.set(data, forKey: keyPrefix + "custom")
            defaults.set(custom, forKey: keyPrefix + "provider")
        }
        legacyOpenAIKeys.forEach(defaults.removeObject(forKey:))
    }

    /// One-time move of the routing older builds added for one model into the saved extra body, so it
    /// shows (and can be edited) in settings like any other provider option.
    private static func migrateRouting(_ defaults: UserDefaults) {
        let key = keyPrefix + "routingMigrated"
        guard !defaults.bool(forKey: key) else { return }
        defer { defaults.set(true, forKey: key) }
        guard let data = defaults.data(forKey: keyPrefix + "custom"),
              var settings = try? JSONDecoder().decode(ReaderCustomTranslationSettings.self, from: data) else { return }
        var changed = false
        if settings.options?.extraBody == nil, let body = TranslationHTTPCodec.legacyExtraBody(baseURL: settings.baseURL, model: settings.model) {
            settings.options = settings.options ?? ReaderTranslationRequestOptions()
            settings.options?.extraBody = body
            changed = true
        }
        let fallbackURL = (settings.fallbackBaseURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if settings.fallbackOptions?.extraBody == nil,
           let body = TranslationHTTPCodec.legacyExtraBody(baseURL: fallbackURL.isEmpty ? settings.baseURL : fallbackURL,
                                                           model: settings.fallbackModel ?? "") {
            settings.fallbackOptions = settings.fallbackOptions ?? ReaderTranslationRequestOptions()
            settings.fallbackOptions?.extraBody = body
            changed = true
        }
        if changed, let encoded = try? JSONEncoder().encode(settings) { defaults.set(encoded, forKey: keyPrefix + "custom") }
    }

    private static func savedGeneration(_ defaults: UserDefaults) -> UInt64 {
        UInt64(max(0, defaults.integer(forKey: keyPrefix + "credentialGeneration")))
    }

    var configuration: RemoteTranslationConfiguration {
        var configuration = RemoteTranslationConfiguration(
            provider: provider,
            apiProtocol: custom.apiProtocol,
            // OpenAI's endpoint is fixed; this canonical form keeps its cache keys.
            baseURL: provider == .openAI ? "https://api.openai.com" : custom.baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            model: model.trimmingCharacters(in: .whitespacesAndNewlines),
            credentialAccount: selectedCredentialAccount,
            credentialGeneration: credentialGeneration,
            instructions: metadataInstructions.isEmpty ? RemoteTranslationConfiguration.defaultInstructions : metadataInstructions,
            reasoningEffort: reasoningEffort,
            // Model defaults may enable reasoning too; only explicit none uses the shorter wait.
            timeout: reasoningEffort == .none ? 120 : 300,
            retryCount: ReaderTranslationRequestOptions.defaultPrimaryRetryCount
        )
        custom.options?.apply(to: &configuration)
        return configuration
    }

    /// Server of the fallback model: its own when set, else the primary one.
    var fallbackBaseURL: String {
        let own = (custom.fallbackBaseURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return own.isEmpty ? custom.baseURL : own
    }
    var fallbackCredentialAccount: String {
        RemoteTranslationProvider(baseURL: fallbackBaseURL) == .openAI ? Self.credentialAccount : Self.customCredentialAccount(fallbackBaseURL)
    }

    /// The fallback model's request (its own server, reasoning and options when set); nil without one.
    var fallbackConfiguration: RemoteTranslationConfiguration? {
        let fallback = (custom.fallbackModel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fallback.isEmpty else { return nil }
        let primary = configuration
        let provider = RemoteTranslationProvider(baseURL: fallbackBaseURL)
        var configuration = RemoteTranslationConfiguration(
            provider: provider, apiProtocol: custom.fallbackAPIProtocol ?? primary.apiProtocol,
            baseURL: provider == .openAI ? "https://api.openai.com" : fallbackBaseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            model: fallback, credentialAccount: fallbackCredentialAccount, credentialGeneration: credentialGeneration,
            instructions: primary.instructions, reasoningEffort: custom.fallbackReasoningEffort ?? .modelDefault, timeout: 300,
            retryCount: ReaderTranslationRequestOptions.defaultFallbackRetryCount)
        custom.fallbackOptions?.apply(to: &configuration)
        return configuration
    }

    static func setAutomaticTranslation(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: keyPrefix + "automatic")
        NotificationCenter.default.post(name: changed, object: nil)
    }

    func validate() throws {
        guard overlay.opacity.isFinite, (0.2...1).contains(overlay.opacity),
              (1...64).contains(maximumConcurrentRequests),
              ReaderTranslationDiskCache.limitChoices.contains(cacheLimitBytes)
        else { throw RemoteTranslationError.invalidRequest("Invalid OCR or overlay setting.") }
        let languages = translationSourceLanguages
        guard languages.count <= AutomaticSourceLanguageDetector.supportedLanguageCodes.count,
              Set(languages).count == languages.count,
              languages.allSatisfy({ AutomaticSourceLanguageDetector.supportedLanguageCodes.contains($0) })
        else { throw RemoteTranslationError.invalidRequest("Invalid translation source-language filter.") }
        if usesOCRLanguagePolicy {
            let supported = IPhoneOCRSettings.translatedSourceLanguageCodes
            guard sourceLanguage == "auto" || supported.contains(ReaderTranslationLanguageFilter.canonical(sourceLanguage)),
                  translationSourceLanguages.allSatisfy({ supported.contains(ReaderTranslationLanguageFilter.canonical($0)) }) else {
                throw RemoteTranslationError.invalidRequest(NSLocalizedString("TRANSLATION_OCR_MANGA_HELP"))
            }
        }
        _ = try configuration.validatedEndpoint()
        try RemoteTranslationRequest(
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            sourceText: "validation"
        ).validate()
    }

    func save(
        defaults: UserDefaults = .standard,
        apiKey: String = "",
        fallbackAPIKey: String = "",
        credentialStore: any TranslationCredentialManaging = KeychainTranslationCredentialStore()
    ) throws {
        try validate()
        try persist(defaults: defaults, apiKey: apiKey, fallbackAPIKey: fallbackAPIKey, credentialStore: credentialStore, notify: true)
    }

    /// Preserve form edits while incomplete; requests still validate before sending.
    func autosave(
        defaults: UserDefaults = .standard,
        apiKey: String = "",
        fallbackAPIKey: String = "",
        credentialStore: any TranslationCredentialManaging = KeychainTranslationCredentialStore()
    ) throws {
        try persist(defaults: defaults, apiKey: apiKey, fallbackAPIKey: fallbackAPIKey, credentialStore: credentialStore, notify: false)
    }

    private func persist(
        defaults: UserDefaults, apiKey: String, fallbackAPIKey: String = "",
        credentialStore: any TranslationCredentialManaging, notify: Bool
    ) throws {
        var replacement = overlay
        replacement.enforceSourceReplacement()
        let overlayData = try JSONEncoder().encode(replacement)
        let customData = try JSONEncoder().encode(custom)
        // Encode everything before mutating credentials or preferences.
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        var generation = max(credentialGeneration, Self.savedGeneration(defaults))
        if !key.isEmpty, (try? credentialStore.secret(for: selectedCredentialAccount)) != key {
            try credentialStore.save(key, for: selectedCredentialAccount)
            generation = max(generation, Self.savedGeneration(defaults)) &+ 1
        }
        let fallbackKey = fallbackAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fallbackKey.isEmpty, (try? credentialStore.secret(for: fallbackCredentialAccount)) != fallbackKey {
            try credentialStore.save(fallbackKey, for: fallbackCredentialAccount)
            generation = max(generation, Self.savedGeneration(defaults)) &+ 1
        }
        defaults.set(overlayData, forKey: Self.keyPrefix + "overlay")
        defaults.set(RemoteTranslationProvider.custom.rawValue, forKey: Self.keyPrefix + "provider")
        Self.retiredKeys.forEach(defaults.removeObject(forKey:))
        defaults.set(showsTranslation, forKey: Self.keyPrefix + "automatic")
        defaults.set(translatePages, forKey: Self.keyPrefix + "pages")
        for (path, key) in TitleTranslationKind.allCases.map(\.setting) { defaults.set(self[keyPath: path], forKey: Self.keyPrefix + key) }
        defaults.set(translateLargeFilterOptions, forKey: Self.keyPrefix + "largeFilterOptions")
        defaults.set(customData, forKey: Self.keyPrefix + "custom")
        defaults.set(maximumConcurrentRequests, forKey: Self.keyPrefix + "concurrency")
        defaults.set(targetLanguage, forKey: Self.keyPrefix + "targetLanguage")
        defaults.set(Int(clamping: generation), forKey: Self.keyPrefix + "credentialGeneration")
        let previousCacheLimit = defaults.object(forKey: Self.keyPrefix + "cacheLimitBytes") as? NSNumber
        defaults.set(cacheLimitBytes, forKey: Self.keyPrefix + "cacheLimitBytes")
        if defaults === UserDefaults.standard {
            if previousCacheLimit?.int64Value != cacheLimitBytes {
                Task { try? await ReaderTranslationDiskCache.shared.setByteLimit(cacheLimitBytes) }
            }
            Task { try? await ReaderTranslationDiskCache.shared.refreshSavedSettings() }
        }
        if notify { NotificationCenter.default.post(name: Self.changed, object: nil) }
    }

    mutating func deleteKey(
        defaults: UserDefaults = .standard,
        credentialStore: any TranslationCredentialManaging = KeychainTranslationCredentialStore()
    ) throws {
        try credentialStore.deleteSecret(for: selectedCredentialAccount)
        // Publish immediately without committing unrelated edits in the settings form.
        credentialGeneration = max(credentialGeneration, Self.savedGeneration(defaults)) &+ 1
        defaults.set(Int(clamping: credentialGeneration), forKey: Self.keyPrefix + "credentialGeneration")
        if defaults === UserDefaults.standard {
            Task { try? await ReaderTranslationDiskCache.shared.refreshSavedSettings() }
        }
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }
}
