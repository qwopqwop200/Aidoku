import SwiftUI

struct ReaderTranslationSettingsView: View {
    @State private var settings = ReaderTranslationSettings()
    @State private var apiKey = ""
    @State private var fallbackAPIKey = ""
    @State private var hasKey = false
    @State private var message: String?
    @State private var cachedBytes: Int64 = 0
    @State private var clearingCache = false
    @StateObject private var connectionTest = ReaderTranslationConnectionTest()
    @StateObject private var fallbackConnectionTest = ReaderTranslationConnectionTest()
    @FocusState private var keyFocused: Bool
    @State private var pendingChange: Task<Void, Never>?
    @State private var autoCheck: Task<Void, Never>?

    private let languages: [(String, String)] = [
        ("ko", "한국어"), ("en", "English"), ("ja", "日本語"), ("zh-Hans", "简体中文"),
        ("zh-Hant", "繁體中文"), ("es", "Español"), ("fr", "Français"), ("de", "Deutsch"),
        ("pt", "Português"), ("it", "Italiano"), ("ru", "Русский"), ("vi", "Tiếng Việt")
    ]

    var body: some View {
        List {
            translateSection
            providerSection
            fallbackSection
            cacheSection
        }
        .navigationTitle(NSLocalizedString("TRANSLATION_TITLE"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refreshCredential() }
        .task { cachedBytes = (try? await ReaderTranslationDiskCache.shared.statistics().bytes) ?? 0 }
        .onDisappear {
            saveKey()
            if !fallbackAPIKey.isEmpty { autosave(fallbackAPIKey: fallbackAPIKey) }
            publishPendingChange()
            connectionTest.reset()
            fallbackConnectionTest.reset()
        }
        // Re-check the connection once provider editing pauses.
        .onChange(of: settings.configuration) { _ in scheduleConnectionCheck() }
        .onChange(of: settings.fallbackConfiguration) { _ in fallbackConnectionTest.reset() }
        .onChange(of: settings.sourceLanguage) { _ in connectionTest.reset() }
        .onChange(of: settings.targetLanguage) { _ in connectionTest.reset() }
        .onChange(of: apiKey) { _ in connectionTest.reset() }
        .onChange(of: keyFocused) { focused in
            guard !focused else { return }
            let typed = !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            saveKey()
            if typed { scheduleConnectionCheck() }
        }
        .alert(NSLocalizedString("TRANSLATION_TITLE"), isPresented: Binding(
            get: { message != nil }, set: { if !$0 { message = nil } }
        )) {
            Button(NSLocalizedString("OK"), role: .cancel) { message = nil }
        } message: {
            Text(message ?? "")
        }
    }

    private typealias AppTextKind = (key: String, isOn: WritableKeyPath<ReaderTranslationSettings, Bool>, id: String)

    private static let appTextKinds: [AppTextKind] = [
        ("TRANSLATION_SHORT_MANGA_TITLES", \.translateMangaTitles, "translation.mangaTitles"),
        ("TRANSLATION_SHORT_CHAPTER_TITLES", \.translateChapterTitles, "translation.chapterTitles"),
        ("TRANSLATION_SHORT_AUTHORS", \.translateAuthors, "translation.authors"),
        ("TRANSLATION_SHORT_TAGS", \.translateMangaTags, "translation.mangaTags"),
        ("TRANSLATION_SHORT_DESCRIPTIONS", \.translateMangaDescriptions, "translation.mangaDescriptions"),
        ("TRANSLATION_SHORT_SOURCE_LABELS", \.translateSourceLabels, "translation.sourceLabels"),
    ]

    private var translateSection: some View {
        Section {
            Toggle(NSLocalizedString("TRANSLATION_AUTOMATIC"), isOn: persistedSettings.translatePages)
                .accessibilityIdentifier("translation.automatic")
            ForEach(Self.appTextKinds.indices, id: \.self) { index in
                let kind = Self.appTextKinds[index]
                Toggle(NSLocalizedString(kind.key), isOn: persistedSettings[dynamicMember: kind.isOn])
                    .accessibilityIdentifier(kind.id)
                if kind.isOn == \ReaderTranslationSettings.translateSourceLabels, settings.translateSourceLabels {
                    Toggle(NSLocalizedString("TRANSLATION_LARGE_FILTER_OPTIONS"), isOn: persistedSettings.translateLargeFilterOptions)
                        .accessibilityIdentifier("translation.largeFilterOptions")
                }
            }
            Picker(NSLocalizedString("TRANSLATION_TARGET"), selection: persistedSettings.targetLanguage) {
                ForEach(languages, id: \.0) { code, title in Text(title).tag(code) }
            }
        } header: {
            Text(NSLocalizedString("TRANSLATION_ALSO"))
        }
    }

    private var concurrencyChoices: [Int] { Array(1...PipelinePerformanceProfile.current.providerConcurrencyCap) }

    // Show the effective value; the device caps larger saved values.
    private var concurrency: Binding<Int> {
        Binding(get: { min(settings.maximumConcurrentRequests, concurrencyChoices.last ?? 1) },
                set: { persistedSettings.wrappedValue.maximumConcurrentRequests = $0 })
    }

    private func reasoningTitle(_ effort: OpenAIReasoningEffort) -> String {
        switch effort {
        case .modelDefault: NSLocalizedString("TRANSLATION_MODEL_DEFAULT")
        case .none: NSLocalizedString("TRANSLATION_REASONING_NONE")
        case .minimal: NSLocalizedString("TRANSLATION_REASONING_MINIMAL")
        case .low: NSLocalizedString("TRANSLATION_REASONING_LOW")
        case .medium: NSLocalizedString("TRANSLATION_REASONING_MEDIUM")
        case .high: NSLocalizedString("TRANSLATION_REASONING_HIGH")
        case .xhigh: NSLocalizedString("TRANSLATION_REASONING_XHIGH")
        case .max: NSLocalizedString("TRANSLATION_REASONING_MAX")
        }
    }

    private func textRow(_ key: String, text: Binding<String>, placeholder: String, id: String, url: Bool = false) -> some View {
        HStack {
            Text(NSLocalizedString(key)).lineLimit(1)
            Spacer()
            TextField(placeholder, text: text)
                .foregroundStyle(Color.secondaryLabel)
                .multilineTextAlignment(.trailing)
                .keyboardType(url ? .URL : .default)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier(id)
        }
    }

    private var cacheSection: some View {
        Section {
            Picker(NSLocalizedString("TRANSLATION_CACHE_LIMIT"), selection: persistedSettings.cacheLimitBytes) {
                ForEach(ReaderTranslationDiskCache.limitChoices, id: \.self) { limit in
                    Text(ByteCountFormatter.string(fromByteCount: limit, countStyle: .decimal)).tag(limit)
                }
            }
            .accessibilityIdentifier("translation.cacheLimit")
            HStack {
                Text(NSLocalizedString("TRANSLATION_CACHE_USED"))
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: cachedBytes, countStyle: .decimal)).foregroundStyle(.secondary)
            }
            Button(NSLocalizedString("TRANSLATION_CLEAR_CACHE"), role: .destructive) {
                clearingCache = true
                Task {
                    defer { clearingCache = false }
                    do {
                        try await ReaderTranslationDiskCache.shared.clear()
                        try await ReaderTranslationService.shared.clearCache()
                        if #available(iOS 18.0, *) { await ReaderTranslationPipelineService.shared.clearMemory() }
                        cachedBytes = (try? await ReaderTranslationDiskCache.shared.statistics().bytes) ?? 0
                        message = NSLocalizedString("TRANSLATION_CACHE_CLEARED")
                    } catch { message = error.localizedDescription }
                }
            }
            .disabled(clearingCache)
            .accessibilityIdentifier("translation.clearCache")
        } header: {
            Text(NSLocalizedString("TRANSLATION_CACHE"))
        } footer: {
            Text(NSLocalizedString("TRANSLATION_CACHE_HELP"))
        }
    }

    /// Sampling and request options of the primary model, or of the fallback (concurrency is shared).
    private func optionsPage(fallback: Bool) -> some View {
        let options = options(fallback ? persistedSettings.custom.fallbackOptions : persistedSettings.custom.options)
        let id = fallback ? "translation.fallback" : "translation"
        return List {
            Section {
                if fallback {
                    Picker(NSLocalizedString("TRANSLATION_REASONING"), selection: persistedSettings.custom.fallbackReasoningEffort) {
                        ForEach(OpenAIReasoningEffort.allCases, id: \.self) { effort in
                            Text(reasoningTitle(effort)).tag(effort == .modelDefault ? nil : Optional(effort))
                        }
                    }
                } else {
                    Picker(NSLocalizedString("TRANSLATION_REASONING"), selection: persistedSettings.reasoningEffort) {
                        ForEach(OpenAIReasoningEffort.allCases, id: \.self) { effort in
                            Text(reasoningTitle(effort)).tag(effort)
                        }
                    }
                    .accessibilityIdentifier("translation.reasoning")
                }
                samplingRows(options, id: id)
            } header: {
                Text(NSLocalizedString("TRANSLATION_SAMPLING"))
            }
            Section {
                if fallback {
                    Picker(NSLocalizedString("TRANSLATION_API_FORMAT"), selection: persistedSettings.custom.fallbackAPIProtocol) {
                        Text(NSLocalizedString("TRANSLATION_SAME_AS_PRIMARY")).tag(RemoteTranslationProtocol?.none)
                        Text("Responses").tag(Optional(RemoteTranslationProtocol.responses))
                        Text("Chat Completions").tag(Optional(RemoteTranslationProtocol.chatCompletions))
                    }
                    .accessibilityIdentifier("translation.fallback.apiProtocol")
                } else {
                    Picker(NSLocalizedString("TRANSLATION_CONCURRENCY"), selection: concurrency) {
                        ForEach(concurrencyChoices, id: \.self) { Text(String($0)).tag($0) }
                    }
                    Picker(NSLocalizedString("TRANSLATION_API_FORMAT"), selection: persistedSettings.custom.apiProtocol) {
                        Text("Responses").tag(RemoteTranslationProtocol.responses)
                        Text("Chat Completions").tag(RemoteTranslationProtocol.chatCompletions)
                    }
                    .accessibilityIdentifier("translation.apiProtocol")
                }
                extraRows(options, id: id, fallback: fallback)
            } header: {
                Text(NSLocalizedString("TRANSLATION_REQUEST_OPTIONS"))
            } footer: {
                Text(NSLocalizedString("TRANSLATION_EXTRA_HELP"))
            }
        }
        .navigationTitle(NSLocalizedString(fallback ? "TRANSLATION_FALLBACK" : "TRANSLATION_PROVIDER"))
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) { note in
            guard let field = note.object as? UITextField,
                  field.keyboardType == .numberPad || field.keyboardType == .decimalPad || field.keyboardType == .numbersAndPunctuation
            else { return }
            DispatchQueue.main.async {
                let end = field.endOfDocument
                field.selectedTextRange = field.textRange(from: end, to: end)
            }
        }
    }

    @ViewBuilder
    private func samplingRows(_ options: Binding<ReaderTranslationRequestOptions>, id: String) -> some View {
        numberRow("TRANSLATION_TEMPERATURE", value: options.temperature, placeholder: "1", id: id + ".temperature")
        numberRow("TRANSLATION_TOP_P", value: options.topP, placeholder: "0.95", id: id + ".topP")
        integerRow("TRANSLATION_MAX_TOKENS", value: options.maxOutputTokens, placeholder: NSLocalizedString("TRANSLATION_AUTO"), id: id + ".maxTokens")
        integerRow("TRANSLATION_TOP_K", value: options.topK, placeholder: NSLocalizedString("TRANSLATION_NOT_SENT"), id: id + ".topK")
        numberRow("TRANSLATION_MIN_P", value: options.minP, placeholder: NSLocalizedString("TRANSLATION_NOT_SENT"), id: id + ".minP")
        numberRow("TRANSLATION_FREQUENCY_PENALTY", value: options.frequencyPenalty, placeholder: NSLocalizedString("TRANSLATION_NOT_SENT"),
                  id: id + ".frequencyPenalty", signed: true)
        numberRow("TRANSLATION_PRESENCE_PENALTY", value: options.presencePenalty, placeholder: NSLocalizedString("TRANSLATION_NOT_SENT"),
                  id: id + ".presencePenalty", signed: true)
        numberRow("TRANSLATION_REPETITION_PENALTY", value: options.repetitionPenalty, placeholder: NSLocalizedString("TRANSLATION_NOT_SENT"),
                  id: id + ".repetitionPenalty")
    }

    private func numberRow(_ key: String, value: Binding<Double?>, placeholder: String, id: String, signed: Bool = false) -> some View {
        HStack {
            Text(NSLocalizedString(key)).lineLimit(1)
            Spacer()
            TextField(placeholder, value: value, format: .number.grouping(.never))
                .foregroundStyle(Color.secondaryLabel)
                .multilineTextAlignment(.trailing)
                .keyboardType(.numbersAndPunctuation)
                .submitLabel(.done)
                .accessibilityIdentifier(id)
        }
    }

    private func integerRow(_ key: String, value: Binding<Int?>, placeholder: String, id: String) -> some View {
        HStack {
            Text(NSLocalizedString(key)).lineLimit(1)
            Spacer()
            TextField(placeholder, value: value, format: .number.grouping(.never))
                .foregroundStyle(Color.secondaryLabel)
                .multilineTextAlignment(.trailing)
                .keyboardType(.numbersAndPunctuation)
                .submitLabel(.done)
                .accessibilityIdentifier(id)
        }
    }

    @ViewBuilder
    private func extraRows(_ options: Binding<ReaderTranslationRequestOptions>, id: String, fallback: Bool) -> some View {
        let headers = optional(options.extraHeaders), body = optional(options.extraBody)
        let defaultRetries = fallback ? ReaderTranslationRequestOptions.defaultFallbackRetryCount : ReaderTranslationRequestOptions.defaultPrimaryRetryCount
        let retryCount = Binding<Int>(
            get: { options.wrappedValue.retryCount ?? defaultRetries },
            set: { options.wrappedValue.retryCount = $0 == defaultRetries ? nil : $0 }
        )
        numberRow("TRANSLATION_TIMEOUT", value: options.timeout, placeholder: NSLocalizedString("TRANSLATION_AUTO"), id: id + ".timeout")
        Picker(NSLocalizedString("TRANSLATION_RETRY_COUNT"), selection: retryCount) {
            ForEach(0...RemoteTranslationConfiguration.maximumRetryCount, id: \.self) { count in
                Text(String(count)).tag(count)
            }
        }
        .accessibilityIdentifier(id + ".retryCount")
        VStack(alignment: .leading, spacing: 4) {
            Text(NSLocalizedString("TRANSLATION_EXTRA_HEADERS"))
            TextField(NSLocalizedString("TRANSLATION_EXTRA_HEADERS_PLACEHOLDER"), text: headers, axis: .vertical)
                .font(.callout.monospaced())
                .foregroundStyle(Color.secondaryLabel)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier(id + ".extraHeaders")
            if !Self.parses({ _ = try TranslationHTTPCodec.extraHeaders(headers.wrappedValue) }) {
                Text(NSLocalizedString("TRANSLATION_EXTRA_HEADERS_INVALID")).font(.footnote).foregroundStyle(.red)
            }
        }
        VStack(alignment: .leading, spacing: 4) {
            Text(NSLocalizedString("TRANSLATION_EXTRA_BODY"))
            TextField("{\"top_k\": 20}", text: body, axis: .vertical)
                .font(.callout.monospaced())
                .foregroundStyle(Color.secondaryLabel)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.asciiCapable)
                .accessibilityIdentifier(id + ".extraBody")
            if !Self.parses({ _ = try TranslationHTTPCodec.extraBody(body.wrappedValue) }) {
                Text(NSLocalizedString("TRANSLATION_EXTRA_BODY_INVALID")).font(.footnote).foregroundStyle(.red)
            }
        }
    }

    private static func parses(_ check: () throws -> Void) -> Bool { (try? check()) != nil }

    /// Options with defaults while unset; all-default options are stored as nil.
    private func options(_ value: Binding<ReaderTranslationRequestOptions?>) -> Binding<ReaderTranslationRequestOptions> {
        Binding(get: { value.wrappedValue ?? ReaderTranslationRequestOptions() },
                set: { value.wrappedValue = $0 == ReaderTranslationRequestOptions() ? nil : $0 })
    }

    private var providerSection: some View {
        Section {
            textRow("TRANSLATION_BASE_URL", text: persistedSettings.custom.baseURL,
                    placeholder: ReaderCustomTranslationSettings.openAIBaseURL, id: "translation.baseURL", url: true)
            textRow("TRANSLATION_MODEL", text: persistedSettings.model, placeholder: NSLocalizedString("TRANSLATION_REQUIRED"), id: "translation.model")
            HStack {
                Text(NSLocalizedString("TRANSLATION_KEY")).lineLimit(1)
                Spacer()
                SecureField(hasKey ? NSLocalizedString("TRANSLATION_KEY_SAVED") : (settings.provider == .openAI ? "sk-…" : ""), text: $apiKey)
                    .foregroundStyle(Color.secondaryLabel)
                    .multilineTextAlignment(.trailing)
                    .textContentType(.password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($keyFocused)
                    .onSubmit(saveKey)
                    .accessibilityIdentifier("translation.apiKey")
            }
            .swipeActions {
                if hasKey {
                    Button(NSLocalizedString("TRANSLATION_KEY_DELETE"), role: .destructive, action: deleteKey)
                }
            }
            NavigationLink(destination: optionsPage(fallback: false)) {
                Text(NSLocalizedString("TRANSLATION_OPTIONS_PAGE"))
            }
            connectionTestRows(connectionTest, fallback: false)
        } header: {
            Text(NSLocalizedString("TRANSLATION_PROVIDER"))
        }
    }

    // Asked once when the primary reply is unusable or the request fails.
    private var fallbackSection: some View {
        Section {
            textRow("TRANSLATION_BASE_URL", text: optional(persistedSettings.custom.fallbackBaseURL),
                    placeholder: NSLocalizedString("TRANSLATION_FALLBACK_SAME"), id: "translation.fallbackBaseURL", url: true)
            textRow("TRANSLATION_MODEL", text: optional(persistedSettings.custom.fallbackModel),
                    placeholder: NSLocalizedString("TRANSLATION_FALLBACK_NONE"), id: "translation.fallbackModel")
            if settings.fallbackCredentialAccount != settings.selectedCredentialAccount {
                HStack {
                    Text(NSLocalizedString("TRANSLATION_KEY")).lineLimit(1)
                    Spacer()
                    SecureField("", text: $fallbackAPIKey)
                        .multilineTextAlignment(.trailing)
                        .textContentType(.password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { autosave(fallbackAPIKey: fallbackAPIKey); fallbackAPIKey = "" }
                        .accessibilityIdentifier("translation.fallbackAPIKey")
                }
            }
            NavigationLink(destination: optionsPage(fallback: true)) {
                Text(NSLocalizedString("TRANSLATION_OPTIONS_PAGE"))
            }
            if settings.fallbackConfiguration != nil {
                connectionTestRows(fallbackConnectionTest, fallback: true)
            }
        } header: {
            Text(NSLocalizedString("TRANSLATION_FALLBACK"))
        } footer: {
            Text(NSLocalizedString("TRANSLATION_FALLBACK_HELP"))
        }
    }

    private func optional(_ value: Binding<String?>) -> Binding<String> {
        Binding(get: { value.wrappedValue ?? "" }, set: { value.wrappedValue = $0.isEmpty ? nil : $0 })
    }

    @ViewBuilder
    private func connectionTestRows(_ connectionTest: ReaderTranslationConnectionTest, fallback: Bool) -> some View {
        let id = fallback ? "translation.fallback.test" : "translation.test"
        Button(action: { fallback ? testFallbackConnection() : testConnection() }) {
            HStack {
                Text(NSLocalizedString(connectionTest.state == .running ? "TRANSLATION_TEST_RUNNING" : "TRANSLATION_TEST"))
                Spacer()
                switch connectionTest.state {
                case .running: ProgressView()
                case .success: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .failure: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                case .idle: EmptyView()
                }
            }
        }
        .disabled(connectionTest.state == .running)
        .accessibilityIdentifier(id)
        switch connectionTest.state {
        case .success(let translated):
            Text(translated).font(.footnote).textSelection(.enabled)
                .accessibilityLabel(NSLocalizedString("TRANSLATION_TEST_SUCCESS") + ", " + translated)
                .accessibilityIdentifier(id + ".success")
        case .failure(let error):
            Text(error).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                .accessibilityLabel(NSLocalizedString("TRANSLATION_TEST_FAILURE") + ", " + error)
                .accessibilityIdentifier(id + ".failure")
        case .idle, .running:
            EmptyView()
        }
    }

    private func scheduleConnectionCheck() {
        connectionTest.reset()
        autoCheck?.cancel()
        autoCheck = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, hasKey, !keyFocused else { return }
            testConnection()
        }
    }

    private func testConnection() {
        saveKey()
        let testedSettings = settings
        publishPendingChange()
        connectionTest.start(settings: testedSettings, apiKey: "")
    }

    private func testFallbackConnection() {
        if !fallbackAPIKey.isEmpty { autosave(fallbackAPIKey: fallbackAPIKey); fallbackAPIKey = "" }
        publishPendingChange()
        fallbackConnectionTest.start(settings: settings, apiKey: "", fallback: true)
    }

    // Persist in the setter; switching the credential account clears the key field.
    private var persistedSettings: Binding<ReaderTranslationSettings> {
        Binding(get: { settings }, set: { value in
            let accountChanged = settings.selectedCredentialAccount != value.selectedCredentialAccount
            settings = value
            if accountChanged {
                apiKey = ""
                refreshCredential()
            }
            autosave()
        })
    }

    private func saveKey() {
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        autosave(apiKey: apiKey)
    }

    private func autosave(apiKey: String = "", fallbackAPIKey: String = "") {
        do {
            try settings.autosave(apiKey: apiKey, fallbackAPIKey: fallbackAPIKey)
            settings.credentialGeneration = ReaderTranslationSettings().credentialGeneration
            if !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { hasKey = true }
            // Settings are saved already; only debounce the reader/API update.
            pendingChange?.cancel()
            pendingChange = Task { @MainActor in
                do { try await Task.sleep(nanoseconds: 600_000_000) } catch { return }
                publishPendingChange()
            }
        } catch { message = error.localizedDescription }
    }

    private func publishPendingChange() {
        guard pendingChange != nil else { return }
        pendingChange?.cancel()
        pendingChange = nil
        NotificationCenter.default.post(name: ReaderTranslationSettings.changed, object: nil)
    }

    private func deleteKey() {
        do {
            connectionTest.reset()
            try settings.deleteKey()
            hasKey = false
            apiKey = ""
        } catch { message = error.localizedDescription }
    }

    private func refreshCredential() {
        hasKey = false
        do {
            hasKey = try KeychainTranslationCredentialStore().containsSecret(for: settings.selectedCredentialAccount)
        } catch { message = error.localizedDescription }
    }
}
