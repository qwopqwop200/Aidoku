import UIKit

/// App-side owner of the page pipeline: resource policy, provider call, admission and cache.
@available(iOS 18.0, *)
actor ReaderTranslationPipelineService {
    static let shared = ReaderTranslationPipelineService(warmProvider: {
        ReaderTranslationService.shared.warmProviderConnection(settings: $0)
    })
    // Keep the "v2-" spelling: renaming would drop every cached page.
    /// Bump when the translated blocks (S1-S5) can change; keys both cache rows.
    static let version = "v2-pipeline-3"
    /// Bump when S4b boxes or S6-S9 can change; re-renders from stored blocks. A stored page repaints
    /// its text (S10) at every load, so an S10-only change needs no bump.
    static let renderVersion = "v2-render-11"

    enum Failure: Error { case imageUnavailable }

    typealias ModelLoader = @Sendable () throws -> PipelineModels
    typealias BlockTranslator = @Sendable (
        _ blocks: [PipelineBlock], _ pageSize: CGSize, _ settings: ReaderTranslationSettings, _ imageJPEG: Data?,
        _ priority: TranslationRequestPriority
    ) async throws -> [PipelineBlock]

    private let loadModels: ModelLoader
    private let translateBlocks: BlockTranslator
    /// Opens the provider connection during S1-S4 (only the live service; tests stay offline).
    private let warmProvider: (@Sendable (ReaderTranslationSettings) -> Void)?
    private let diskCache: ReaderTranslationDiskCache?
    private var models: PipelineModels?
    private var loading: Task<PipelineModels, Error>?
    private var loadID: UInt64 = 0
    private var modelGeneration: UInt64 = 0
    /// A released set still held by a running page; reused instead of loading a second copy.
    private weak var retiredModels: PipelineModels?
    /// Compute admission for S1-S4 (front) and S6-S10 (back); neither is held while
    /// merely waiting for the provider.
    nonisolated let frontSlots: PipelineComputeSlots
    nonisolated let backSlots: PipelineComputeSlots
    /// Coalesced page work: it runs at its best current consumer's rank (visible demand promotes a
    /// look-ahead; a consumer that leaves counts as look-ahead, so a left page never outranks the visible one).
    private var inflight: [String: Flight] = [:]
    /// Finished bitmaps by cache key, including non-persisted (temporary) pages.
    private var memory = PipelinePageMemoryCache()
    /// Disk reads + decodes of stored page bitmaps, shared by concurrent lookups of one key.
    private var storedLoads: [String: Task<CGImage?, Never>] = [:]
    /// Provider requests by page key, joined by a later computation of the same page.
    nonisolated let paidRequests = PipelinePaidRequests()
    /// Bumped per page key by a retranslate: runs started before it store nothing (no old page over the new one).
    nonisolated let refreshes = PipelineRefreshEpochs()
    private let availableMemory: @Sendable () -> UInt64
    private let memoryProfile: PipelinePerformanceProfile

    private final class Flight {
        let task: Task<PageOutput, Error>
        let priorities: TranslationRequestPrioritySet
        let stages: PipelineStageRelay
        var consumers = 0
        init(task: Task<PageOutput, Error>, priorities: TranslationRequestPrioritySet, stages: PipelineStageRelay) {
            self.task = task
            self.priorities = priorities
            self.stages = stages
        }
    }
    private var memoryObserver: NSObjectProtocol?

    init(
        loadModels: @escaping ModelLoader = {
            // Two detector instances at >= 7 GB physical memory.
            let large = ProcessInfo.processInfo.physicalMemory >= 7 * 1_024 * 1_024 * 1_024
            return try PipelineModels.load(bundle: .main, detectorInstances: large ? 2 : 1, inpainterInstances: 1)
        },
        translateBlocks: @escaping BlockTranslator = { blocks, size, settings, jpeg, priority in
            try await ReaderTranslationService.shared.translatePipeline(blocks, pageSize: size, settings: settings,
                                                                   imageJPEG: jpeg, priority: priority)
        },
        diskCache: ReaderTranslationDiskCache? = .shared,
        observesMemoryWarnings: Bool = true,
        frontSlots: Int = PipelinePerformanceProfile.current.frontSlots, backSlots: Int = PipelinePerformanceProfile.current.backSlots,
        availableMemory: @escaping @Sendable () -> UInt64 = { ProcessMemory.available() },
        memoryProfile: PipelinePerformanceProfile = .current,
        warmProvider: (@Sendable (ReaderTranslationSettings) -> Void)? = nil
    ) {
        self.warmProvider = warmProvider
        self.availableMemory = availableMemory
        self.memoryProfile = memoryProfile
        let visibleFront = PipelineVisibleFront()
        self.frontSlots = PipelineComputeSlots(count: frontSlots, visibleFront: visibleFront)
        self.backSlots = PipelineComputeSlots(count: backSlots, visibleFront: visibleFront)
        self.loadModels = loadModels
        self.translateBlocks = translateBlocks
        self.diskCache = diskCache
        if observesMemoryWarnings {
            memoryObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                Task {
                    await self.releaseModels()
                    await self.clearMemory()
                }
            }
        }
    }

    deinit { memoryObserver.map(NotificationCenter.default.removeObserver) }

    /// Loads every pipeline model once per session (lazily, off the cooperative pool).
    func residentModels() async throws -> PipelineModels {
        if let models { return models }
        if let retiredModels {
            models = retiredModels
            return retiredModels
        }
        // Join a load that outlived a release rather than holding two model sets.
        if let loading { return try await loading.value }
        let generation = modelGeneration
        let loader = loadModels
        let task = Task.detached(priority: .userInitiated) {
            let started = ProcessInfo.processInfo.systemUptime
            let loaded = try loader()
            // Cold first predictions (about 0.3 s per instance) here, before any page can share the set.
            try? await loaded.warmUp()
            ReaderTranslationDiagnostics.record("pipeline_models_ready",
                elapsedMilliseconds: (ProcessInfo.processInfo.systemUptime - started) * 1000)
            for (name, ms) in loaded.loadMilliseconds {
                ReaderTranslationDiagnostics.record("pipeline_model_load_" + name, elapsedMilliseconds: ms)
            }
            Task.detached(priority: .utility) {
                _ = try? await loaded.inpainters()
                ReaderTranslationDiagnostics.record("pipeline_model_load_inpainter_ready",
                    elapsedMilliseconds: (ProcessInfo.processInfo.systemUptime - started) * 1000)
            }
            return loaded
        }
        loading = task
        loadID &+= 1
        let id = loadID
        do {
            let loaded = try await task.value
            if loadID == id { loading = nil }
            if modelGeneration == generation, models == nil {
                models = loaded
            } else if models == nil {
                retiredModels = loaded
            }
            return loaded
        } catch {
            if loadID == id { loading = nil }
            throw error
        }
    }

    /// Reader-open warm-up; failures surface on the first page instead.
    func prewarm() async { _ = try? await residentModels() }

    /// Memory pressure: drop the resident set; running pages keep their reference, but the
    /// recognizer they share sheds to one handle (about 130-150 MB each) right away.
    func releaseModels() {
        (models ?? retiredModels)?.recognition.shed()
        modelGeneration &+= 1
        if let models { retiredModels = models }
        models = nil
    }

    /// Drops the in-memory page bitmaps (memory pressure; settings reset).
    func clearMemory() {
        memory.removeAll()
        paidRequests.removeAll()
    }

    static func cacheKey(page: String, crop: CGRect, settings: ReaderTranslationSettings) -> String {
        let config = settings.configuration
        var parts: [String] = [
            version, page,
            [crop.minX, crop.minY, crop.width, crop.height].map { String(Double($0)) }.joined(separator: ","),
            config.provider.rawValue, config.apiProtocol.rawValue, config.baseURL, config.model,
            config.credentialAccount, String(config.credentialGeneration), config.reasoningEffort.rawValue,
            config.instructions, settings.sourceLanguage, settings.targetLanguage,
            TranslationHTTPCodec.letteringPolicy, TranslationHTTPCodec.sfxPolicy, TranslationHTTPCodec.backgroundPolicy,
            ReaderTranslationCacheIdentity.encoded(ReaderTranslationLanguageFilter.identity(settings: settings) ?? []),
            ReaderTranslationLanguageFilter.pipelineSourcePolicy
        ]
        // Right-to-left adds nothing, so older (always right-to-left) rows stay valid.
        if settings.readingDirection != .rightToLeft { parts.append("direction:" + settings.readingDirection.rawValue) }
        if let options = config.requestOptionsIdentity { parts.append("options:" + options) }
        let identity = ReaderTranslationCacheIdentity.encoded(parts)
        return "v2-" + version + "-" + identity
    }

    private static func imageKey(_ key: String) -> String { key + "-image-" + renderVersion }
    private static func blocksKey(_ key: String) -> String { key + "-blocks" }

    struct PageOutput: Sendable {
        let image: CGImage
        let timings: PipelineTimings?
        let fromCache: Bool
    }

    /// A finished page without computing (memory, then disk for persisted pages),
    /// so a cached translation is presented without flashing the source.
    /// Stored pages rebuild over the upright `source`; without it only memory and old whole-page rows hit.
    func cachedPage(cacheKey key: String, persists: Bool = true, source: CGImage? = nil) async -> CGImage? {
        if let image = memory.image(for: key) { return image }
        guard persists, let diskCache else { return nil }
        // A tall page is stored as its bands.
        if let source, case let bands = ReaderTranslationTallPage.bands(source), bands.count > 1 {
            guard let canvas = ReaderTranslationTallPage.canvas(source) else { return nil }
            for rows in bands {
                guard let part = ReaderTranslationTallPage.crop(source, rows),
                      let band = await storedPage(ReaderTranslationTallPage.bandKey(key, rows), cache: diskCache, source: part)
                else { return nil }
                ReaderTranslationTallPage.draw(band, rows: rows, into: canvas)
            }
            guard let image = canvas.makeImage() else { return nil }
            remember(image, for: key)
            return image
        }
        return await storedPage(key, cache: diskCache, source: source)
    }

    /// Concurrent lookups of one page share one read and decode, run off this actor.
    private func storedPage(_ key: String, cache: ReaderTranslationDiskCache, source: CGImage?) async -> CGImage? {
        // A lookup without the source cannot rebuild patches, so it never stands in for one with it.
        let loadKey = source == nil ? key : key + "+source"
        if let loading = storedLoads[loadKey] { return await loading.value }
        guard !Task.isCancelled else { return nil }
        let task = Task.detached(priority: Task.currentPriority) { () -> CGImage? in
            let started = ProcessInfo.processInfo.systemUptime
            guard let data = try? await cache.data(for: Self.imageKey(key), kind: .layout) else { return nil }
            let image = ReaderTranslationPagePatches.decode(data, source: source)
            ReaderTranslationDiagnostics.record("stored_page_load", count: data.count,
                elapsedMilliseconds: (ProcessInfo.processInfo.systemUptime - started) * 1000, outcome: image == nil ? 1 : 0)
            return image
        }
        storedLoads[loadKey] = task
        let image = await task.value
        if storedLoads[loadKey] == task { storedLoads[loadKey] = nil }
        if let image { remember(image, for: key) }
        return image
    }

    private func remember(_ image: CGImage, for key: String) {
        let limit = PipelinePageMemoryCache.byteLimit(available: availableMemory(), current: memory.bytes, profile: memoryProfile)
        memory.insert(image, for: key, limit: limit)
    }

    /// Translates one upright page into a rendered bitmap. Calls for the same key share
    /// one computation (foreground promotes a look-ahead), cancelled with its last consumer.
    /// `reusesImage: false` (downloads) never returns a cached (lossy) bitmap: stored translations are
    /// replayed through the pipeline and results are still stored, outside the shared memory cache.
    /// `refresh` (the reader's "retranslate") reads no cached bitmap, stored translation or finished provider
    /// request and starts its own computation; its result replaces the cached page. `stage` hears where the
    /// computation is (nothing for a cached page); a consumer joining a running page hears its latest stage.
    func translatePage(
        _ source: CGImage, cacheKey key: String?, persists: Bool = true, settings: ReaderTranslationSettings,
        priority: TranslationRequestPriority = .foreground, reusesImage: Bool = true, refresh: Bool = false,
        partial: (@Sendable (CGImage) async -> Void)? = nil, stage: (@Sendable (PipelinePageStage) -> Void)? = nil
    ) async throws -> PageOutput {
        try Task.checkCancellation()
        let bands = ReaderTranslationTallPage.bands(source)
        if bands.count > 1 {
            return try await translateBands(source, bands: bands, cacheKey: key, persists: persists, settings: settings,
                                            priority: priority, reusesImage: reusesImage, refresh: refresh,
                                            partial: partial, stage: stage)
        }
        let relay = PipelineStageRelay(stage)
        guard let key else {
            return try await compute(source, key: nil, persists: false, settings: settings, priority: priority, stages: relay)
        }
        guard reusesImage else {
            return try await compute(source, key: key, persists: persists, settings: settings, priority: priority,
                                     reusesImage: false, stages: relay)
        }
        if refresh {
            refreshes.bump(key)
            memory.remove(key)
            paidRequests.remove(key)
        } else if let image = memory.image(for: key) {
            return PageOutput(image: image, timings: nil, fromCache: true)
        }
        let flight: Flight
        let consumer = UUID()
        if !refresh, let existing = inflight[key] {
            flight = existing
            flight.priorities.set(priority, for: consumer)
        } else {
            let priorities = TranslationRequestPrioritySet()
            priorities.set(priority, for: consumer)
            let stages = PipelineStageRelay()
            let epoch = refreshes.epoch(key)
            let task = Task { [weak self] () throws -> PageOutput in
                guard let self else { throw CancellationError() }
                let output = try await self.compute(source, key: key, persists: persists, settings: settings,
                                                    priority: .shared(priorities), reusesImage: !refresh,
                                                    replays: !refresh, stages: stages)
                if self.refreshes.epoch(key) == epoch { await self.remember(output.image, for: key) }
                return output
            }
            flight = Flight(task: task, priorities: priorities, stages: stages)
            // A running page left behind (refresh) keeps its own consumers.
            inflight[key] = flight
        }
        flight.consumers += 1
        if let stage { flight.stages.observe(consumer, stage) }
        defer { leave(key, flight, consumer) }
        // A cancelled consumer returns at once instead of waiting for the others' page.
        return try await PipelineResumeOnce.result(of: flight.task)
    }

    /// A tall page: each band runs as a page of its own (own cache rows) and is drawn over the source as it
    /// finishes; `partial` gets the page after each band but the last.
    private func translateBands(
        _ source: CGImage, bands: [Range<Int>], cacheKey key: String?, persists: Bool, settings: ReaderTranslationSettings,
        priority: TranslationRequestPriority, reusesImage: Bool, refresh: Bool, partial: (@Sendable (CGImage) async -> Void)?,
        stage: (@Sendable (PipelinePageStage) -> Void)?
    ) async throws -> PageOutput {
        if refresh, let key {
            refreshes.bump(key)
            memory.remove(key)
        } else if reusesImage, let key, let image = memory.image(for: key) {
            return PageOutput(image: image, timings: nil, fromCache: true)
        }
        let epoch = key.map { refreshes.epoch($0) }
        let parts = bands.compactMap { ReaderTranslationTallPage.crop(source, $0) }
        guard parts.count == bands.count, let canvas = ReaderTranslationTallPage.canvas(source) else { throw Failure.imageUnavailable }
        var timings = PipelineTimings(), fromCache = true, done = 0
        try await withThrowingTaskGroup(of: (Range<Int>, PageOutput).self) { group in
            for (rows, part) in zip(bands, parts) {
                let bandKey = key.map { ReaderTranslationTallPage.bandKey($0, rows) }
                group.addTask {
                    (rows, try await self.translatePage(part, cacheKey: bandKey, persists: persists, settings: settings,
                                                        priority: priority, reusesImage: reusesImage, refresh: refresh,
                                                        stage: stage))
                }
            }
            for try await (rows, output) in group {
                ReaderTranslationTallPage.draw(output.image, rows: rows, into: canvas)
                fromCache = fromCache && output.fromCache
                timings.stages.merge(output.timings?.stages ?? [:], uniquingKeysWith: +)
                done += 1
                if done < bands.count, let partial, let image = canvas.makeImage() { await partial(image) }
            }
        }
        guard let image = canvas.makeImage() else { throw Failure.imageUnavailable }
        if reusesImage, let key, refreshes.epoch(key) == epoch { remember(image, for: key) }
        return PageOutput(image: image, timings: fromCache ? nil : timings, fromCache: fromCache)
    }

    private func leave(_ key: String, _ flight: Flight, _ consumer: UUID) {
        flight.stages.remove(consumer)
        // A paid request that outlives the page then waits behind the visible page's work.
        flight.priorities.set(.prefetch, for: consumer)
        flight.consumers -= 1
        guard flight.consumers <= 0 else { return }
        // Stop the shared work as soon as nobody is left.
        flight.task.cancel()
        if inflight[key] === flight { inflight[key] = nil }
    }

    func consumerCount(_ key: String) -> Int { inflight[key]?.consumers ?? 0 }

    private func compute(
        _ source: CGImage, key: String?, persists: Bool, settings: ReaderTranslationSettings, priority: TranslationRequestPriority,
        reusesImage: Bool = true, replays: Bool = true, stages: PipelineStageRelay
    ) async throws -> PageOutput {
        try Task.checkCancellation()
        let cache = key == nil || !persists ? nil : diskCache
        if reusesImage, let key, let cache, let image = await storedPage(key, cache: cache, source: source) {
            try Task.checkCancellation()
            return PageOutput(image: image, timings: nil, fromCache: true)
        }
        stages.send(.recognizing)
        let replayBlocks: [PipelineStoredTranslation]? = if replays, let key, let cache,
            let data = try? await cache.data(for: Self.blocksKey(key), kind: .translation) { PipelineStoredTranslation.decode(data) } else { nil }
        try Task.checkCancellation()
        let translationGeneration = await cache?.currentGeneration(settings: settings, kind: .translation)
        let layoutGeneration = await cache?.currentGeneration(settings: settings, kind: .layout)
        let decodedBytes = TranslationImageWorkBudget.decodedBytes(width: UInt64(source.width), height: UInt64(source.height))
        let required = TranslationImageWorkBudget.requiredHeadroom(decodedBytes: decodedBytes)
        let hold = PipelineSlotHold(front: frontSlots, back: backSlots)
        defer { hold.releaseAll() }
        // Memory admission (reclaims caches and models when short), rechecked once a front slot is
        // held: the pages that ran while this one waited for the slot have spent that headroom.
        while true {
            try await TranslationImageWorkBudget.shared.withPermit(priority: priority, decodedBytes: decodedBytes) {}
            try await hold.acquireFront(priority: priority)
            try Task.checkCancellation()
            if ProcessMemory.available() >= required { break }
            hold.releaseFront()
        }
        let models = try await residentModels()
        let translate = translateBlocks
        let paid = paidRequests
        let refreshes = refreshes, epoch = key.map { refreshes.epoch($0) }
        /// False once a retranslate of this page started after this run: its rows would overwrite the new ones.
        let current: @Sendable () -> Bool = { key.map { refreshes.epoch($0) == epoch } ?? true }
        let failure = PipelineTranslationFailureBox()
        let earlyStore = PipelineStoreTaskBox()
        let page = PipelinePage(id: key ?? UUID().uuidString, image: source, readingDirection: settings.readingDirection)
        if replayBlocks == nil { warmProvider?(settings) }
        // Encode the provider's page JPEG concurrently with S1-S4.
        let jpegTask: Task<Data, Error>? = replayBlocks == nil && settings.includePageImage
            ? Task.detached(priority: priority.isForeground ? .userInitiated : .utility) {
                try ReaderTranslationImagePreparation.translationJPEG(UIImage(cgImage: source))
            } : nil
        defer { jpegTask?.cancel() }
        let translator: PipelineTranslator = { page, blocks in
            stages.send(.translating)
            defer { stages.send(.painting) }
            do {
                if let replayBlocks { return Self.replay(replayBlocks, onto: blocks) }
                try Task.checkCancellation()
                return try await Self.translateEligible(blocks, settings: settings) { eligible in
                    let jpeg = try await jpegTask?.value
                    try Task.checkCancellation()
                    let pageSize = CGSize(width: page.width, height: page.height)
                    let ids = Set(eligible.map(\.id))
                    // A sent request is paid for: if the page is left, it still finishes and
                    // stores its translations so coming back replays them.
                    func send(_ id: UUID?, _ priority: TranslationRequestPriority) -> Task<[PipelineBlock], Error> {
                        Task { () throws -> [PipelineBlock] in
                            let translated: [PipelineBlock]
                            do {
                                translated = try await translate(eligible, pageSize, settings, jpeg, priority)
                            } catch {
                                if let key, let id { paid.remove(key, id: id) }
                                throw error
                            }
                            // The row is written beside S9/S10: a full cache's commit and eviction take ms.
                            if let key, let cache, let translationGeneration {
                                let merged = Self.merged(translated, into: blocks, eligible: ids)
                                earlyStore.set(Task {
                                    guard current(), let data = PipelineStoredTranslation.encode(merged) else { return }
                                    try? await cache.store(data, for: Self.blocksKey(key), kind: .translation,
                                                           generation: translationGeneration)
                                })
                            }
                            return translated
                        }
                    }
                    guard let key else { return try await PipelinePaidRequest.awaitUnlessCancelled(send(nil, priority)) }
                    // The same page computed again (re-entered before its answer was stored, reloaded, or
                    // downloaded while read) sends the same request: join it. A failed one is sent anew once.
                    let request = PipelinePaidRequests.Request(blocks: eligible, pageSize: pageSize,
                                                               image: jpeg.map(ReaderTranslationCacheIdentity.digest))
                    for attempt in 0..<2 {
                        let sent = paid.request(for: key, request, priority: priority, send: send)
                        guard sent.joined else { return try await PipelinePaidRequest.awaitUnlessCancelled(sent.task) }
                        do {
                            return try await PipelinePaidRequest.join(sent.task, priorities: sent.priorities, priority: priority)
                        } catch where attempt == 0 {
                            try Task.checkCancellation()
                        }
                    }
                    throw CancellationError()
                }
            } catch {
                failure.store(error)
                throw error
            }
        }
        let hooks = PipelineHooks(
            // S1-S4 are done: free the front slot before the provider call starts.
            frontFinished: { hold.releaseFront() },
            acquireBack: {
                try await hold.acquireBack(priority: priority)
                // S6-S10 allocate mask and inpaint buffers: free idle caches first when short. Never
                // waits, since this page's own S1-S4 buffers are part of the shortfall.
                _ = await TranslationImageWorkBudget.reclaimIdleResources(requiredHeadroom: required)
            },
            releaseBack: { hold.releaseBack() },
            predictTranslated: { blocks in
                if let replayBlocks {
                    return Set(Self.replay(replayBlocks, onto: blocks).filter(PipelineLayout.isPaintable).map(\.id))
                }
                return Self.eligibleForTranslation(blocks, settings: settings)
            },
            predictOutput: replayBlocks.map { stored in { @Sendable blocks in Self.replay(stored, onto: blocks) } },
            recognitionRank: { priority.schedulingRank },
            isForeground: { priority.isForeground },
            capturesBackground: key != nil && cache != nil)
        let result = await TranslationPipeline.run(page, models: models, translate: translator, hooks: hooks)
        hold.releaseAll()
        try Task.checkCancellation()
        if let error = failure.error { throw error }
        guard let output = result.output else { throw Failure.imageUnavailable }
        // Paid output is kept when only rendering failed, so a retry needs no provider call.
        let rendered = result.failure == nil
        let translated = rendered || Self.renderOnlyFailure(result.failure)
        if let key, let cache, translated {
            // Patch encoding and the disk write run after the page is returned for display.
            // A page nothing was erased on is its source: no patch at all.
            let blocks = result.blocks, placed = result.placed, background = result.background ?? (output === source ? [] : nil)
            let storesBlocks = replayBlocks == nil
            Task.detached(priority: .utility) {
                guard current() else { return }
                if storesBlocks, let translationGeneration, let data = PipelineStoredTranslation.encode(blocks) {
                    // The final row must land after the early one.
                    await earlyStore.task?.value
                    try? await cache.store(data, for: Self.blocksKey(key), kind: .translation, generation: translationGeneration)
                }
                let started = ProcessInfo.processInfo.systemUptime
                if rendered, let layoutGeneration,
                   let data = ReaderTranslationPagePatches.encode(output, background: background, blocks: blocks, placed: placed) {
                    ReaderTranslationDiagnostics.record("stored_page_store", count: data.count,
                        elapsedMilliseconds: (ProcessInfo.processInfo.systemUptime - started) * 1000)
                    try? await cache.store(data, for: Self.imageKey(key), kind: .layout, generation: layoutGeneration)
                }
            }
        }
        return PageOutput(image: output, timings: result.timings, fromCache: false)
    }

    /// Whether every recorded page failure is in a rendering stage (the blocks are complete).
    static func renderOnlyFailure(_ failure: String?) -> Bool {
        guard let failure else { return true }
        return failure.components(separatedBy: "; ").allSatisfy { part in
            ["s7:", "s9:", "back:"].contains { part.hasPrefix($0) }
        }
    }

    /// Source-language policy: only eligible blocks are sent; others keep their source pixels.
    static func eligibleForTranslation(_ blocks: [PipelineBlock], settings: ReaderTranslationSettings) -> Set<Int> {
        Set(PipelineTranslation.translatable(blocks).filter {
            ReaderTranslationLanguageFilter.allowsPipelineSource($0.sourceText, settings: settings)
        }.map(\.id))
    }

    static func translateEligible(
        _ blocks: [PipelineBlock], settings: ReaderTranslationSettings,
        translate: ([PipelineBlock]) async throws -> [PipelineBlock]
    ) async throws -> [PipelineBlock] {
        let eligible = eligibleForTranslation(blocks, settings: settings)
        guard !eligible.isEmpty else { return blocks }
        let translated = try await translate(blocks.filter { eligible.contains($0.id) })
        return merged(translated, into: blocks, eligible: eligible)
    }

    static func merged(_ translated: [PipelineBlock], into blocks: [PipelineBlock], eligible: Set<Int>) -> [PipelineBlock] {
        let byID = Dictionary(translated.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return blocks.map { eligible.contains($0.id) ? byID[$0.id] ?? $0 : $0 }
    }

    /// Reapplies cached translations to a deterministic re-run of the same page.
    static func replay(_ stored: [PipelineStoredTranslation], onto blocks: [PipelineBlock]) -> [PipelineBlock] {
        let byID = Dictionary(stored.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return blocks.map { block in
            guard let match = byID[block.id], match.sourceText == block.sourceText else { return block }
            var output = block
            output.translation = match.translation
            output.role = match.role
            return output
        }
    }
}

/// What a stored page replays: the provider's answer per block. S1-S4 are deterministic and re-run,
/// so geometry and style are not stored (about a fifth of the full blocks).
struct PipelineStoredTranslation: Codable, Equatable {
    let id: Int
    let sourceText: String
    let translation: String?
    let role: PipelineRole

    private enum CodingKeys: String, CodingKey { case id = "i", sourceText = "s", translation = "t", role = "r" }

    init(_ block: PipelineBlock) {
        id = block.id
        sourceText = block.sourceText
        translation = block.translation
        role = block.role
    }

    static func encode(_ blocks: [PipelineBlock]) -> Data? { try? JSONEncoder().encode(blocks.map(Self.init)) }

    /// Rows written before this format hold the full blocks.
    static func decode(_ data: Data) -> [Self]? {
        let decoder = JSONDecoder()
        return (try? decoder.decode([Self].self, from: data)) ?? (try? decoder.decode([PipelineBlock].self, from: data))?.map(Self.init)
    }
}

/// Bounded LRU of finished pipeline page bitmaps; the budget comes from `PipelinePerformanceProfile`.
struct PipelinePageMemoryCache {
    static let minimumBytes = 32 * 1_024 * 1_024
    static let maximumBytes = 192 * 1_024 * 1_024

    private var entries: [String: (image: CGImage, cost: Int)] = [:]
    private var order: [String] = []
    private(set) var bytes = 0
    var count: Int { entries.count }

    static func byteLimit(available: UInt64, current: Int, profile: PipelinePerformanceProfile = .normal) -> Int {
        let reserve = profile.minimumHeadroom
        let spare = available > reserve ? available - reserve : 0
        let divisor = UInt64(max(1, profile.pageCacheSpareDivisor))
        let allowance = min(UInt64(profile.pageCacheMaximumBytes), spare / divisor + UInt64(max(0, current)) / divisor)
        return max(profile.pageCacheMinimumBytes, Int(allowance))
    }

    static func cost(_ image: CGImage) -> Int { image.bytesPerRow * image.height }

    mutating func image(for key: String) -> CGImage? {
        guard let entry = entries[key] else { return nil }
        touch(key)
        return entry.image
    }

    mutating func insert(_ image: CGImage, for key: String, limit: Int) {
        let cost = Self.cost(image)
        remove(key)
        guard cost <= limit else { return }
        while bytes + cost > limit, let oldest = order.first { remove(oldest) }
        entries[key] = (image, cost)
        order.append(key)
        bytes += cost
    }

    mutating func remove(_ key: String) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        bytes -= entry.cost
        order.removeAll { $0 == key }
    }

    mutating func removeAll() {
        entries.removeAll()
        order.removeAll()
        bytes = 0
    }

    private mutating func touch(_ key: String) {
        guard let index = order.firstIndex(of: key) else { return }
        order.remove(at: index)
        order.append(key)
    }
}

/// Priority-ordered counting semaphore: foreground (or promoted) waiters are
/// admitted before look-ahead, FIFO within a rank; waiting is cancellable. With two or
/// more slots, look-ahead never takes the last free one, so a visible page starts at once,
/// and no look-ahead is admitted while a visible page is in S1-S4 (`visibleFront`).
final class PipelineComputeSlots: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let priority: TranslationRequestPriority
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var available: Int
    private let foregroundReserve: Int
    private var waiters: [Waiter] = []
    let visibleFront: PipelineVisibleFront?

    init(count: Int, visibleFront: PipelineVisibleFront? = nil) {
        available = max(1, count)
        foregroundReserve = count >= 2 ? 1 : 0
        self.visibleFront = visibleFront
        visibleFront?.observe { [weak self] in self?.admitWaiting() }
    }

    func acquire(priority: TranslationRequestPriority) async throws {
        try Task.checkCancellation()
        let id = UUID()
        // A waiter raised to foreground may take the reserved slot at once.
        priority.observeChanges { [weak self] in self?.admitWaiting() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let admitted = lock.withLock {
                    waiters.append(Waiter(id: id, priority: priority, continuation: continuation))
                    return takeAdmitted()
                }
                admitted.forEach { $0.resume() }
            }
        } onCancel: {
            let cancelled: Waiter? = lock.withLock {
                guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return waiters.remove(at: index)
            }
            cancelled?.continuation.resume(throwing: CancellationError())
        }
    }

    func release() {
        let admitted = lock.withLock {
            available += 1
            return takeAdmitted()
        }
        admitted.forEach { $0.resume() }
    }

    func admitWaiting() {
        let admitted = lock.withLock { takeAdmitted() }
        admitted.forEach { $0.resume() }
    }

    /// Under the lock: the waiters to resume. Ranks are read now so a promoted look-ahead jumps ahead.
    private func takeAdmitted() -> [CheckedContinuation<Void, Error>] {
        var admitted: [CheckedContinuation<Void, Error>] = []
        while available > 0, !waiters.isEmpty {
            var best = 0
            for index in waiters.indices.dropFirst()
            where waiters[index].priority.schedulingRank < waiters[best].priority.schedulingRank {
                best = index
            }
            let foreground = waiters[best].priority.isForeground
            guard available > (foreground ? 0 : foregroundReserve), foreground || visibleFront?.isBusy != true else { break }
            available -= 1
            admitted.append(waiters.remove(at: best).continuation)
        }
        return admitted
    }
}

/// One page's slot ownership across the pipeline's provider boundary.
final class PipelineSlotHold: @unchecked Sendable {
    private let lock = NSLock()
    private let front: PipelineComputeSlots
    private let back: PipelineComputeSlots
    private var holdsFront = false
    private var holdsBack = false
    private var visibleEntry: UUID?

    init(front: PipelineComputeSlots, back: PipelineComputeSlots) {
        self.front = front
        self.back = back
    }

    func acquireFront(priority: TranslationRequestPriority) async throws {
        try await front.acquire(priority: priority)
        let entry = front.visibleFront?.enter(priority)
        lock.withLock { holdsFront = true; visibleEntry = entry }
    }

    func acquireBack(priority: TranslationRequestPriority) async throws {
        try await back.acquire(priority: priority)
        lock.withLock { holdsBack = true }
    }

    func releaseFront() {
        if let entry = lock.withLock({ () -> UUID? in defer { visibleEntry = nil }; return visibleEntry }) {
            front.visibleFront?.leave(entry)
        }
        release(\.holdsFront, front)
    }
    func releaseBack() { release(\.holdsBack, back) }

    private func release(_ held: ReferenceWritableKeyPath<PipelineSlotHold, Bool>, _ slots: PipelineComputeSlots) {
        let release = lock.withLock { () -> Bool in
            defer { self[keyPath: held] = false }
            return self[keyPath: held]
        }
        if release { slots.release() }
    }

    func releaseAll() {
        releaseFront()
        releaseBack()
    }
}

/// Pages holding a front slot. While one of them is visible, look-ahead S1-S4 and S6-S10 wait:
/// they share the phone's ANE and GPU with it and would stretch the visible page's path to its LLM call.
final class PipelineVisibleFront: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [UUID: TranslationRequestPriority] = [:]
    private var observers: [@Sendable () -> Void] = []

    var isBusy: Bool { lock.withLock { Array(entries.values) }.contains(where: \.isForeground) }

    func observe(_ action: @escaping @Sendable () -> Void) { lock.withLock { observers.append(action) } }

    func enter(_ priority: TranslationRequestPriority) -> UUID {
        let id = UUID()
        lock.withLock { entries[id] = priority }
        // A visible page that is left (or a promoted look-ahead) changes what may run beside it.
        priority.observeChanges { [weak self] in self?.notify() }
        return id
    }

    func leave(_ id: UUID) {
        _ = lock.withLock { entries.removeValue(forKey: id) }
        notify()
    }

    private func notify() { lock.withLock { observers }.forEach { $0() } }
}

/// Records the provider error so a failed S5 fails the page.
final class PipelineTranslationFailureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Error?
    var error: Error? { lock.withLock { stored } }
    func store(_ error: Error) { lock.withLock { if stored == nil { stored = error } } }
}

/// Per page key, how many retranslates started; a run stores only while its count is current.
final class PipelineRefreshEpochs: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    func epoch(_ key: String) -> Int { lock.withLock { counts[key] ?? 0 } }
    func bump(_ key: String) { lock.withLock { counts[key, default: 0] += 1 } }
}

/// The write of a page's blocks row made when its provider reply arrives.
final class PipelineStoreTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Task<Void, Never>?
    var task: Task<Void, Never>? { lock.withLock { stored } }
    func set(_ task: Task<Void, Never>) { lock.withLock { stored = task } }
}

/// Build-time pipeline performance profile. `AIDOKU_DEVELOPER_PERFORMANCE` builds (`Aidoku.xcconfig`)
/// relax memory caps and raise concurrency by physical memory and cores; every other build
/// and any test host uses `normal`.
struct PipelinePerformanceProfile: Equatable, Sendable {
    /// Image admission: max(minimum, decoded * multiplier + reserve).
    var minimumHeadroom: UInt64
    var decodeWorkingMultiplier: UInt64
    var decodeReserve: UInt64
    /// Finished-page LRU: max(minimum, min(maximum, spare / divisor + current / divisor)).
    var pageCacheMinimumBytes: Int
    var pageCacheMaximumBytes: Int
    var pageCacheSpareDivisor: Int
    /// Compute slots for S1-S4 (front) and S6-S10 (back); S6-S8 overlap the provider call.
    var frontSlots: Int
    var backSlots: Int
    /// Pages added to the reader's automatic look-ahead count.
    var lookaheadExtraPages: Int
    /// Upper bound on concurrent pipeline provider (LLM) requests.
    var providerConcurrencyCap: Int

    private static let mib: UInt64 = 1_024 * 1_024
    private static let gib: UInt64 = 1_024 * mib
    /// Headroom the developer profile never spends.
    static let safetyMargin: UInt64 = 512 * mib

    static let normal = Self(
        minimumHeadroom: 1_280 * mib, decodeWorkingMultiplier: 3, decodeReserve: 512 * mib,
        pageCacheMinimumBytes: 32 * Int(mib), pageCacheMaximumBytes: 192 * Int(mib), pageCacheSpareDivisor: 4,
        frontSlots: 2, backSlots: 2, lookaheadExtraPages: 0, providerConcurrencyCap: 3)

    /// The profile of this process (fixed at first use).
    static let current: Self = {
#if AIDOKU_DEVELOPER_PERFORMANCE
        let environment = ProcessInfo.processInfo.environment
        let testHost = environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil
            || NSClassFromString("XCTestCase") != nil
        if testHost { return normal }
        return developer(physicalMemory: ProcessInfo.processInfo.physicalMemory,
                         processorCount: ProcessInfo.processInfo.activeProcessorCount)
#else
        normal
#endif
    }()

    /// Device classes use the physical memory iOS reports (a "6 GB" iPhone reports about 5.5 GiB).
    private static func developer(physicalMemory: UInt64, processorCount: Int) -> Self {
        var profile: Self
        if physicalMemory >= 11 * gib {
            profile = Self(
                minimumHeadroom: 640 * mib, decodeWorkingMultiplier: 3, decodeReserve: 256 * mib,
                pageCacheMinimumBytes: 96 * Int(mib), pageCacheMaximumBytes: 768 * Int(mib), pageCacheSpareDivisor: 2,
                frontSlots: 4, backSlots: 4, lookaheadExtraPages: 5, providerConcurrencyCap: 8)
        } else if physicalMemory >= 7 * gib {
            profile = Self(
                minimumHeadroom: 768 * mib, decodeWorkingMultiplier: 3, decodeReserve: 320 * mib,
                pageCacheMinimumBytes: 64 * Int(mib), pageCacheMaximumBytes: 512 * Int(mib), pageCacheSpareDivisor: 3,
                frontSlots: 3, backSlots: 4, lookaheadExtraPages: 4, providerConcurrencyCap: 6)
        } else if physicalMemory >= 5 * gib {
            profile = Self(
                minimumHeadroom: 896 * mib, decodeWorkingMultiplier: 3, decodeReserve: 384 * mib,
                pageCacheMinimumBytes: 64 * Int(mib), pageCacheMaximumBytes: 320 * Int(mib), pageCacheSpareDivisor: 3,
                frontSlots: 3, backSlots: 3, lookaheadExtraPages: 1, providerConcurrencyCap: 4)
        } else {
            return normal
        }
        // Clamp slots to [normal, cores / 2], headroom above the margin, cache to 1/16 of memory.
        let slotCeiling = max(normal.frontSlots, max(1, processorCount) / 2)
        profile.frontSlots = max(normal.frontSlots, min(profile.frontSlots, slotCeiling))
        profile.backSlots = max(normal.backSlots, min(profile.backSlots, slotCeiling))
        profile.minimumHeadroom = max(safetyMargin, profile.minimumHeadroom)
        profile.decodeReserve = max(safetyMargin / 2, profile.decodeReserve)
        let cacheCeiling = Int(clamping: max(UInt64(normal.pageCacheMaximumBytes), physicalMemory / 16))
        profile.pageCacheMaximumBytes = min(profile.pageCacheMaximumBytes, cacheCeiling)
        profile.pageCacheMinimumBytes = min(profile.pageCacheMinimumBytes, profile.pageCacheMaximumBytes)
        return profile
    }

    func requiredHeadroom(decodedBytes: UInt64) -> UInt64 {
        let (working, overflow) = decodedBytes.multipliedReportingOverflow(by: decodeWorkingMultiplier)
        let (total, additionOverflow) = working.addingReportingOverflow(decodeReserve)
        return overflow || additionOverflow ? .max : max(minimumHeadroom, total)
    }

    func lookaheadCount(automatic: Int) -> Int { automatic + lookaheadExtraPages }

    func providerConcurrency(setting: Int) -> Int { max(1, min(providerConcurrencyCap, setting)) }
}

/// Awaits a provider request; a cancelled waiter throws at once while the request keeps
/// running (at most `maximumOrphans` at a time, otherwise it is cancelled).
enum PipelinePaidRequest {
    static let maximumOrphans = 2
    private static let orphans = PipelineOrphanCounter()

    static func awaitUnlessCancelled<T: Sendable>(_ request: Task<T, Error>) async throws -> T {
        try await PipelineResumeOnce.result(of: request) {
            if orphans.adopt(request, limit: maximumOrphans) == false { request.cancel() }
        }
    }

    /// Awaits another page's request at this page's rank while waiting; a cancelled waiter throws at once
    /// and leaves the request to its owner.
    static func join<T: Sendable>(
        _ request: Task<T, Error>, priorities: TranslationRequestPrioritySet, priority: TranslationRequestPriority
    ) async throws -> T {
        let consumer = UUID()
        priorities.set(priority, for: consumer)
        defer { priorities.set(.prefetch, for: consumer) }
        return try await PipelineResumeOnce.result(of: request)
    }
}

/// Provider requests by page key, the finished ones kept for a few pages: a page computed again before its
/// answer reached the disk cache (or that is never stored) joins its earlier request instead of paying twice.
/// Only an identical request is joined, so the page gets the answer its own request would have got.
final class PipelinePaidRequests: @unchecked Sendable {
    struct Request: Equatable {
        let blocks: [PipelineBlock]
        let pageSize: CGSize
        /// Digest of the page JPEG sent with it.
        let image: String?
    }
    static let capacity = 16
    private struct Entry {
        let id: UUID
        let request: Request
        let task: Task<[PipelineBlock], Error>
        let priorities: TranslationRequestPrioritySet
    }
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var order: [String] = []

    /// The running or finished request for `key` when it matches, otherwise `send`'s, registered (it
    /// removes itself on failure; registering under the lock orders that after the insert). A request runs at
    /// its best waiter's rank: a static priority is wrapped in a set joiners can raise.
    func request(
        for key: String, _ request: Request, priority: TranslationRequestPriority,
        send: (UUID, TranslationRequestPriority) -> Task<[PipelineBlock], Error>
    ) -> (task: Task<[PipelineBlock], Error>, joined: Bool, priorities: TranslationRequestPrioritySet) {
        lock.withLock {
            if let entry = entries[key], entry.request == request { return (entry.task, true, entry.priorities) }
            let priorities: TranslationRequestPrioritySet
            if case .shared(let shared) = priority {
                priorities = shared
            } else {
                priorities = TranslationRequestPrioritySet()
                priorities.set(priority, for: UUID())
            }
            let id = UUID()
            let task = send(id, .shared(priorities))
            let entry = Entry(id: id, request: request, task: task, priorities: priorities)
            if entries.updateValue(entry, forKey: key) == nil { order.append(key) }
            while order.count > Self.capacity { entries[order.removeFirst()] = nil }
            return (task, false, priorities)
        }
    }

    /// Without `id`, whatever request `key` holds (a retranslation must not join the finished one).
    func remove(_ key: String, id: UUID? = nil) {
        lock.withLock {
            guard let entry = entries[key], id == nil || entry.id == id else { return }
            entries[key] = nil
            order.removeAll { $0 == key }
        }
    }

    func removeAll() {
        lock.withLock {
            entries.removeAll()
            order.removeAll()
        }
    }
}

/// Where a page's computation is, for the reader's waiting status.
enum PipelinePageStage: Int, Comparable, Sendable {
    case recognizing, translating, painting

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Fans one computation's stage out to its consumers; a consumer that joins late hears the latest stage at once.
final class PipelineStageRelay: @unchecked Sendable {
    typealias Observer = @Sendable (PipelinePageStage) -> Void
    private let lock = NSLock()
    private var stage: PipelinePageStage?
    private var observers: [UUID: Observer] = [:]

    init(_ observer: Observer? = nil) {
        if let observer { observers[UUID()] = observer }
    }

    func send(_ stage: PipelinePageStage) {
        let observers = lock.withLock {
            self.stage = stage
            return Array(self.observers.values)
        }
        observers.forEach { $0(stage) }
    }

    func observe(_ id: UUID, _ observer: @escaping Observer) {
        let current = lock.withLock {
            observers[id] = observer
            return stage
        }
        current.map(observer)
    }

    func remove(_ id: UUID) { _ = lock.withLock { observers.removeValue(forKey: id) } }
}

/// Counts provider requests that outlive their page; each is released when it finishes.
final class PipelineOrphanCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func adopt<T: Sendable>(_ request: Task<T, Error>, limit: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard count < limit else { return false }
        count += 1
        Task { [weak self] in
            _ = await request.result
            self?.lock.withLock { self?.count -= 1 }
        }
        return true
    }
}

/// Resumes a continuation exactly once (result or cancellation, whichever comes first),
/// including a resume that arrives before the continuation is installed.
final class PipelineResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var pending: Result<T, Error>?
    private var done = false

    /// `task`'s result; a cancelled waiter runs `onCancel` and throws at once instead of waiting.
    static func result(of task: Task<T, Error>, onCancel: @Sendable () -> Void = {}) async throws -> T {
        let once = PipelineResumeOnce<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                once.install(continuation)
                Task { once.resume(with: await task.result) }
            }
        } onCancel: {
            onCancel()
            once.resume(with: .failure(CancellationError()))
        }
    }

    func install(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if let pending {
            done = true
            lock.unlock()
            continuation.resume(with: pending)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func resume(with result: Result<T, Error>) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        guard let continuation else { pending = pending ?? result; lock.unlock(); return }
        done = true
        self.continuation = nil
        lock.unlock()
        continuation.resume(with: result)
    }
}
