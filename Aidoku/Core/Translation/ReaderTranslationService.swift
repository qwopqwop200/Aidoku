import UIKit

actor ReaderTranslationService {
    static let shared = ReaderTranslationService(warmsOCROnReaderOpen: true)
    private let client: RemoteTranslating
    private let warmsOCROnReaderOpen: Bool
    private var service: TranslationService?
    // One permit stays free for the visible page while look-ahead and downloads fill the rest.
    private let limiter = TranslationProviderRequestLimiter(maximumConcurrentRequests: 16, foregroundReserve: 1)

    private var activeReaders: Set<UUID> = []
    private var metadataGeneration: UInt64 = 0
    private var metadataTasks: [UUID: Task<[ReaderTranslationRegion], Error>] = [:]
    private var metadataWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]

    // Active readers pause metadata work (per owner) and warm the page models on open.
    func setReaderActive(_ active: Bool, owner: UUID) {
        if active {
            guard activeReaders.insert(owner).inserted else { return }
            metadataGeneration &+= 1
            for task in metadataTasks.values { task.cancel() }
            if warmsOCROnReaderOpen {
                let warmsConnection = ReaderTranslationSettings().shouldProcessReaderPages
                if #available(iOS 18.0, *), warmsConnection {
                    Task(priority: .utility) { await ReaderTranslationPipelineService.shared.prewarm() }
                }
                let configuration = ReaderTranslationSettings().configuration
                Task(priority: .utility) { [client] in
                    await client.prepare(configuration: configuration)
                    // The first page's request then skips connection setup.
                    if warmsConnection { await client.warmConnection(configuration: configuration) }
                }
            }
        } else {
            activeReaders.remove(owner)
            guard activeReaders.isEmpty else { return }
            let waiters = metadataWaiters
            metadataWaiters.removeAll()
            for waiter in waiters.values { waiter.resume() }
        }
    }

    private func waitForMetadataAdmission() async throws {
        while !activeReaders.isEmpty {
            try Task.checkCancellation()
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else { metadataWaiters[id] = continuation }
                }
            } onCancel: {
                Task { await self.cancelMetadataWaiter(id) }
            }
        }
        try Task.checkCancellation()
    }

    private func cancelMetadataWaiter(_ id: UUID) {
        metadataWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    func translateMetadata(
        regions: [ReaderTranslationRegion], settings: ReaderTranslationSettings,
        priority: MetadataTranslationPriority = .mangaTitle
    ) async throws -> [ReaderTranslationRegion] {
        while true {
            try await waitForMetadataAdmission()
            guard activeReaders.isEmpty else { continue }
            let generation = metadataGeneration
            let id = UUID()
            let task = Task { try await self.translateMetadataText(regions: regions, settings: settings, priority: priority) }
            metadataTasks[id] = task
            let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
            metadataTasks.removeValue(forKey: id)
            try Task.checkCancellation()
            // Only reader preemption retries; other failures are thrown.
            if case .failure = result, task.isCancelled, generation != metadataGeneration { continue }
            return try result.get()
        }
    }

    /// Metadata has no page image, so it never enters the page route.
    private func translateMetadataText(
        regions: [ReaderTranslationRegion], settings: ReaderTranslationSettings,
        priority: MetadataTranslationPriority
    ) async throws -> [ReaderTranslationRegion] {
        try Task.checkCancellation()
        let sourceOwners = regions
        let regions = ReaderTranslationLanguageFilter.apply(regions, settings: settings)
        let eligibleIDs = Set(regions.map(\.id))
        guard !regions.isEmpty else {
            return ReaderTranslationLanguageFilter.preservingExcludedSource(
                original: sourceOwners, translated: [], eligibleIDs: eligibleIDs)
        }
        let plans = NativeTranslationBatchPlanner.makeBatches(
            candidates: regions.enumerated().map {
                NativeTranslationBatchCandidate(inputIndex: $0.offset,
                    segment: .init(id: $0.element.id, text: $0.element.source))
            },
            sourceLanguage: settings.sourceLanguage, targetLanguage: settings.targetLanguage)
        let service = try translationService()
        // The limiter is shared with page requests, so it must use the same per-device cap.
        let concurrency = PipelinePerformanceProfile.current.providerConcurrency(setting: settings.maximumConcurrentRequests)
        await limiter.setMaximumConcurrentRequests(concurrency)
        let progress = try ReaderTranslationProgress(regions: regions, plans: plans, configuration: settings.configuration)
        let results = try await BoundedTranslationBatchExecutor.translate(
            plans.map(\.request), configuration: settings.configuration, service: service,
            maximumConcurrentRequests: concurrency, priority: .metadata(priority))
        for (index, result) in results.enumerated() {
            await progress.complete(index: index, result: result)
        }
        try Task.checkCancellation()
        return ReaderTranslationLanguageFilter.preservingExcludedSource(
            original: sourceOwners, translated: await progress.snapshot(), eligibleIDs: eligibleIDs)
    }

    init(client: RemoteTranslating = RemoteTranslationClient(), warmsOCROnReaderOpen: Bool = false) {
        self.client = client
        self.warmsOCROnReaderOpen = warmsOCROnReaderOpen
    }

    private func translationService() throws -> TranslationService {
        if let service { return service }
        let service = TranslationService(client: client, cache: TranslationCache(), providerRequestLimiter: limiter)
        self.service = service
        return service
    }

    func clearCache() async throws {
        try await service?.purgeCache()
    }

    /// Called when a page starts S1-S4 that will need a provider request (throttled per origin).
    nonisolated func warmProviderConnection(settings: ReaderTranslationSettings) {
        let configuration = settings.configuration
        Task(priority: .utility) { [client] in await client.warmConnection(configuration: configuration) }
    }

    /// S5: one page request through the live client, sharing the provider limit.
    @available(iOS 18.0, *)
    func translatePipeline(
        _ blocks: [PipelineBlock], pageSize: CGSize, settings: ReaderTranslationSettings, imageJPEG: Data?,
        priority: TranslationRequestPriority = .foreground
    ) async throws -> [PipelineBlock] {
        try Task.checkCancellation()
        let configuration = settings.configuration
        _ = try configuration.validatedEndpoint()
        let concurrency = PipelinePerformanceProfile.current.providerConcurrency(setting: settings.maximumConcurrentRequests)
        await limiter.setMaximumConcurrentRequests(concurrency)
        let client = client
        // A series page reads its settled names and votes its reply's names (no extra request).
        let glossaryKey = settings.glossaryKey
        let glossary = if let glossaryKey { await TranslationGlossaryStore.shared.glossary(glossaryKey) } else { PipelineGlossary?.none }
        // Transient failures retry after 1 s and 3 s outside the permit; invalid responses once.
        var attempt = 0
        while true {
            do {
                return try await limiter.withPermit(priority: priority) {
                    try await PipelineTranslation.translate(
                        blocks, pageSize: pageSize, client: client, configuration: configuration,
                        fallback: settings.fallbackConfiguration, sourceLanguage: settings.sourceLanguage, targetLanguage: settings.targetLanguage,
                        imageJPEG: imageJPEG, glossary: glossary) { terms in
                            guard let glossaryKey else { return }
                            Task { await TranslationGlossaryStore.shared.record(terms, into: glossaryKey) }
                        }
                }
            } catch {
                guard attempt < Self.retryCount(after: error), Self.isTransient(error, attempt: attempt), !Task.isCancelled else {
                    throw error
                }
                try await Task.sleep(nanoseconds: Self.retryDelay(after: error, attempt: attempt))
                attempt += 1
            }
        }
    }

    static let retryDelays: [UInt64] = [1_000_000_000, 3_000_000_000]
    /// A shared-pool rate limit (429) clears in seconds; an untranslated page costs more than the wait.
    static let rateLimitDelays: [UInt64] = [2_000_000_000, 5_000_000_000, 10_000_000_000]

    static func isRateLimit(_ error: Error) -> Bool {
        if case .httpStatus(429, _)? = error as? RemoteTranslationError { return true }
        return false
    }

    static func retryCount(after error: Error) -> Int { isRateLimit(error) ? rateLimitDelays.count : retryDelays.count }

    /// A first connection loss is usually a reused idle connection the server had closed; the
    /// retry opens a new one, so it need not wait. Other failures keep the 1 s / 3 s backoff.
    static func retryDelay(after error: Error, attempt: Int) -> UInt64 {
        if attempt == 0, case .transport(.networkConnectionLost)? = error as? RemoteTranslationError { return 0 }
        if isRateLimit(error) { return rateLimitDelays[min(attempt, rateLimitDelays.count - 1)] }
        return retryDelays[min(attempt, retryDelays.count - 1)]
    }

    /// Provider failures worth an automatic retry (a malformed response only on the first attempt).
    static func isTransient(_ error: Error, attempt: Int) -> Bool {
        if case .invalidResponse? = error as? RemoteTranslationError { return attempt == 0 }
        return RemoteTranslationError.isServerOrNetworkFailure(error)
    }
}

/// Applies completed metadata batches under the request's reuse identity.
actor ReaderTranslationProgress {
    private var regions: [ReaderTranslationRegion]
    private let inputIndices: [[String: Int]]
    private let expected: [Int: NativeTranslationReuseIdentity]

    init(regions: [ReaderTranslationRegion], plans: [NativeTranslationBatchPlan], configuration: RemoteTranslationConfiguration) throws {
        self.regions = regions
        self.inputIndices = plans.map(\.inputIndicesBySegmentID)
        var expected: [Int: NativeTranslationReuseIdentity] = [:]
        for plan in plans {
            for (id, identity) in try NativeTranslationReuseIdentity.identitiesBySegmentID(configuration: configuration, request: plan.request) {
                if let index = plan.inputIndicesBySegmentID[id] { expected[index] = identity }
            }
        }
        self.expected = expected
        // Keep a reusable translation only while its identity still matches.
        for index in regions.indices {
            guard regions[index].translationRecoveryFailure == nil,
                  let old = regions[index].translationReuseIdentity,
                  let identity = expected[index], regions[index].translation != nil,
                  old == identity || old.canRemainVisibleWhileRefreshing(expected: identity) else {
                self.regions[index].translation = nil
                self.regions[index].translationReuseIdentity = nil
                self.regions[index].keepsClassifiedSFXSource = false
                continue
            }
        }
    }

    func complete(index: Int, result: RemoteTranslationBatchResult) {
        for segment in result.translations {
            if let inputIndex = inputIndices[index][segment.id], let identity = expected[inputIndex] {
                regions[inputIndex].applyTranslation(segment)
                regions[inputIndex].translationReuseIdentity = identity
                regions[inputIndex].translationRecoveryFailure = nil
            }
        }
    }

    func snapshot() -> [ReaderTranslationRegion] { regions }
}
