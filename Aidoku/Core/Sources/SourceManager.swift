//
//  SourceManager.swift
//  Aidoku
//
//  Created by Skitty on 1/10/22.
//

import AidokuRunner
import CoreData
import Foundation
import UIKit
import ZIPFoundation

actor SourceManager {
    static let shared = SourceManager()

    static let directory = FileManager.default.applicationSupportDirectory.appendingPathComponent("Sources", isDirectory: true)
    static let oldDirectory = FileManager.default.documentDirectory.appendingPathComponent("Sources", isDirectory: true) // used for migration

    @MainActor var store: SourceStore { SourceStore.shared }

    private var sourcesByKey: [String: AidokuRunner.Source] = [:]
    private var disabledSourceKeys: Set<String> = []
    private var unavailableSourceReasons: [String: String] = [:]
    private var sourceLoadOwnership = SourceLoadOwnership()
    private var importingSourceKeys: Set<String> = []
    private var clearingSources = false
    private var importWaiters: [CheckedContinuation<Void, Never>] = []
    private var sourceLanguageCodes: Set<String> = []
    private var publicationRevision: UInt64 = 0

    private var sourceListURLs: Set<URL>
    private var sourceListLanguageCodes: Set<String> = []

    private var loadSourcesTask: Task<(), Never>?
    private var loadSourceListsTask: Task<(), Never>?

    private enum SourceListLoadState {
        case loading
        case loaded(SourceList)
        case unavailable
    }

    private struct SourceListStreamSubscriber {
        let generation: Int
        let continuation: AsyncStream<URL>.Continuation
    }

    private var sourceListStates: [URL: SourceListLoadState] = [:]
    private var sourceListStreamSubscribers: [UUID: SourceListStreamSubscriber] = [:]
    private var sourceListLoadGeneration = 0

    var sourceListLoadFinished = false

    private init() {
        sourceListURLs = AppSettings.browse.sourceLists.get()
        disabledSourceKeys = AppSettings.browse.disabledSources.get()
    }

    // queue the loading of sources and source lists
    func start() {
        startSourcesLoadIfNeeded()
        startSourceListsReload()
    }

    private func startSourcesLoadIfNeeded() {
        guard loadSourcesTask == nil else { return }
        loadSourcesTask = Task {
            await reloadSources()
        }
    }
}

// MARK: Source Loading
extension SourceManager {
    func waitForSourcesLoad() async {
        startSourcesLoadIfNeeded()
        await loadSourcesTask?.value
    }

    func reloadSources() async {
        var ticket = sourceLoadOwnership.beginSnapshot()
        while true {
            await waitForImports()
            guard let refreshed = sourceLoadOwnership.refreshedSnapshot(ticket) else { return }
            ticket = refreshed
            await installDefaultLocalSourceIfNeeded()
            let snapshot = await getInstalledSources()
            guard sourceLoadOwnership.isCurrent(ticket) else {
                guard let refreshed = sourceLoadOwnership.refreshedSnapshot(ticket) else { return }
                ticket = refreshed
                continue
            }
            sourcesByKey = snapshot.sources
            unavailableSourceReasons = snapshot.unavailableReasons
            loadSourceLanguages()
            await publishSourceState()
            guard sourceLoadOwnership.isCurrent(ticket) else { return }
            notifySourcesLoaded(keys: sourcesByKey.keys)

            await loadLegacySourceFilters()
            return
        }
    }

    // Outside the local.* namespace, so removing the source's settings keeps the user's choice.
    static let localDefaultRegistrationKey = "Browse.localDefaultRegistrationCompleted"

    private func installDefaultLocalSourceIfNeeded() async {
        guard !UserDefaults.standard.bool(forKey: Self.localDefaultRegistrationKey) else { return }
        let disabled = disabledSourceKeys.contains(LocalSourceRunner.sourceKey)
        let success = await CoreDataManager.shared.container.performBackgroundTask { context in
            if UserDefaults.standard.bool(forKey: Self.localDefaultRegistrationKey) { return true }
            if !disabled, CoreDataManager.shared.getSource(key: LocalSourceRunner.sourceKey, context: context) == nil {
                let config = CustomSourceConfig.local
                let object = CoreDataManager.shared.createSource(source: config.toSource(), context: context)
                object.customSource = config.encode() as NSObject
            }
            return context.saveLogging("Failed to register default local source", rollback: false)
        }
        if success { UserDefaults.standard.set(true, forKey: Self.localDefaultRegistrationKey) }
    }

    // Importing a file is an explicit request to use local files, including after deletion.
    func ensureLocalSourceForImport() async -> Bool {
        await waitForSourcesLoad()
        if sourcesByKey[LocalSourceRunner.sourceKey] != nil { return true }
        return await createCustomSource(.local) != nil
    }

    private final class LoadedSources: @unchecked Sendable {
        private let lock = NSLock()
        private var table: [NSManagedObjectID: Result<AidokuRunner.Source?, Error>] = [:]
        func set(_ result: Result<AidokuRunner.Source?, Error>, for id: NSManagedObjectID) { lock.withLock { table[id] = result } }
        func result(for id: NSManagedObjectID) -> Result<AidokuRunner.Source?, Error>? { lock.withLock { table[id] } }
    }

    private struct InstalledSourceSnapshot {
        var sources: [String: AidokuRunner.Source] = [:]
        var unavailableReasons: [String: String] = [:]
    }

    private func getInstalledSources() async -> InstalledSourceSnapshot {
        let objects: [SourceObjectData] = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getSources(context: context).map { $0.toData() }
        }
        let candidates = objects.filter { !disabledSourceKeys.contains($0.id) }
        // Packages are independent: load a few at once, then merge in fetch order so duplicates resolve as before.
        // Each task stores its own result: in optimized builds the (key, result) tuples coming back through
        // group.next() lost their key, so all results but one were dropped and installed sources showed as
        // failed to import.
        let loaded = LoadedSources()
        await withTaskGroup(of: Void.self) { group in
            for (count, dbSource) in candidates.enumerated() {
                if count >= 4 { await group.next() }
                group.addTask {
                    let result: Result<AidokuRunner.Source?, Error>
                    do { result = .success(try await dbSource.loadNewSource()) } catch { result = .failure(error) }
                    loaded.set(result, for: dbSource.objectID)
                }
            }
        }
        let results = candidates.map { loaded.result(for: $0.objectID) ?? .success(nil) }
        var snapshot = InstalledSourceSnapshot()
        for (dbSource, result) in zip(candidates, results) {
            do {
                if let source = try result.get() {
                    if snapshot.sources[source.key] != nil {
                        // remove duplicate coredata sources
                        CoreDataManager.shared.remove(dbSource.objectID)
                    } else {
                        snapshot.sources[source.key] = source
                    }
                } else {
                    snapshot.unavailableReasons[dbSource.id] = NSLocalizedString("SOURCE_IMPORT_FAIL_TEXT")
                    LogManager.logger.error("Source \(dbSource.id) has no package to load (path: \(dbSource.path ?? "nil"), api: \(dbSource.apiVersion ?? "nil"))")
                }
            } catch {
                snapshot.unavailableReasons[dbSource.id] = error.aidokuDescription()
                LogManager.logger.error("Failed to load source \(dbSource.id): \(error)")
            }
        }
        return snapshot
    }

    private func loadLegacySourceFilters() async {
        await withTaskGroup(of: Void.self) { group in
            for source in sourcesByKey.values {
                if let legacySource = source.legacySource {
                    group.addTask {
                        _ = try? await legacySource.getFilters()
                    }
                }
            }
        }
        NotificationCenter.default.post(name: .loadedSourceFilters, object: nil)
    }
}

// MARK: Source List Loading
extension SourceManager {
    func waitForSourceListsLoad() async {
        await loadSourceListsTask?.value
    }

    func startSourceListsReload(skipUpdateNotification: Bool = false) {
        loadSourceListsTask?.cancel()
        finishSourceListStreams()

        sourceListLoadGeneration += 1
        sourceListLoadFinished = false

        let generation = sourceListLoadGeneration
        let urls = sourceListURLs

        sourceListStates = Dictionary(uniqueKeysWithValues: urls.map { ($0, .loading) })

        loadSourceListsTask = Task { [weak self] in
            await self?.loadSourceLists(
                urls: urls,
                generation: generation,
                skipUpdateNotification: skipUpdateNotification
            )
        }
    }

    func streamSourceListsLoad() -> AsyncStream<URL> {
        let (stream, continuation) = AsyncStream<URL>.makeStream()
        let id = UUID()
        let generation = sourceListLoadGeneration

        for url in sourceListURLs {
            guard let state = sourceListStates[url] else { continue }
            if case .loading = state { continue }
            continuation.yield(url)
        }

        if sourceListLoadFinished {
            continuation.finish()
            return stream
        }

        sourceListStreamSubscribers[id] = .init(generation: generation, continuation: continuation)

        continuation.onTermination = { [weak self] _ in
            Task {
                await self?.removeSourceListStreamSubscriber(id)
            }
        }

        return stream
    }

    func getSourceList(url: URL) -> SourceList? {
        guard case let .loaded(sourceList) = sourceListStates[url] else {
            return nil
        }
        return sourceList
    }

    private func removeSourceListStreamSubscriber(_ id: UUID) {
        sourceListStreamSubscribers[id] = nil
    }

    private func loadSourceLists(
        urls: Set<URL>,
        generation: Int,
        skipUpdateNotification: Bool
    ) async {
        await withTaskGroup(of: (URL, SourceList?).self) { group in
            for url in urls {
                group.addTask {
                    let sourceList = await self.loadSourceList(url: url)
                    return (url, sourceList)
                }
            }

            for await (url, sourceList) in group {
                guard !Task.isCancelled, generation == sourceListLoadGeneration else {
                    group.cancelAll()
                    return
                }
                guard sourceListURLs.contains(url) else { continue }

                if let sourceList {
                    sourceListStates[url] = .loaded(sourceList)
                } else {
                    sourceListStates[url] = .unavailable
                }
                for subscriber in sourceListStreamSubscribers.values where subscriber.generation == generation {
                    subscriber.continuation.yield(url)
                }
            }
        }

        guard !Task.isCancelled, generation == sourceListLoadGeneration else { return }

        await loadSourceListLanguages()

        sourceListLoadFinished = true
        loadSourceListsTask = nil

        finishSourceListStreams(generation: generation)

        if !skipUpdateNotification {
            notifySourceListsLoaded()
        }
    }

    private func finishSourceListStreams(generation: Int? = nil) {
        let ids = sourceListStreamSubscribers.compactMap { id, subscriber -> UUID? in
            guard generation == nil || subscriber.generation == generation else {
                return nil
            }
            subscriber.continuation.finish()
            return id
        }

        for id in ids {
            sourceListStreamSubscribers.removeValue(forKey: id)
        }
    }

    static let maximumSourceListBytes = 32 * 1024 * 1024

    private func loadSourceList(url: URL) async -> SourceList? {
        guard let config = try? await SourceNetwork.shared.configuration() else { return nil }
        config.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        // A source list is user-supplied remote JSON; stop streaming instead of buffering any size.
        guard let (data, _) = try? await SourceResponseBody.read(URLRequest(url: url), session: session, policy: { _ in
            .limited(Self.maximumSourceListBytes)
        }) else { return nil }
        let sourceList = try? JSONDecoder().decode(CodableSourceList.self, from: data)

        if let sourceList {
            return sourceList.into(url: url)
        } else {
            return await loadLegacySourceList(url: url, session: session, data: data)
        }
    }

    private func loadLegacySourceList(url: URL, session: URLSession, data: Data) async -> SourceList? {
        let externalSources: [ExternalSourceInfo]? = if !url.pathExtension.isEmpty {
            try? JSONDecoder().decode([ExternalSourceInfo].self, from: data)
        } else {
            if let (data, _) = try? await SourceResponseBody.read(
                URLRequest(url: url.appendingPathComponent("index.min.json")), session: session, policy: { _ in
                    .limited(Self.maximumSourceListBytes)
                }
            ), let sources = try? JSONDecoder().decode([ExternalSourceInfo].self, from: data) {
                sources
            } else {
                nil
            }
        }
        guard var externalSources else { return nil }
        for index in externalSources.indices {
            externalSources[index].sourceUrl = url
        }
        return SourceList(
            url: url,
            name: NSLocalizedString("LEGACY_SOURCE_LIST"),
            sources: externalSources,
            legacy: true
        )
    }
}

// MARK: Source Info Fetching
extension SourceManager {
    func getSourceInfos(sorted: Bool = true, includeDisabled: Bool = true) async -> [SourceInfo] {
        await waitForSourcesLoad()

        var sourceById: [String: ExternalSourceInfo] = [:]
        for state in sourceListStates.values {
            guard case let .loaded(sourceList) = state else { continue }
            for source in sourceList.sources {
                if let existing = sourceById[source.id] {
                    // if a newer version exists, replace it
                    if source.version > existing.version {
                        sourceById[source.id] = source
                    }
                } else {
                    sourceById[source.id] = source
                }
            }
        }

        let objects: [SourceObjectData] = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getSources(context: context).map { $0.toData() }
        }
        var infos: [SourceInfo] = objects
            .compactMap { source in
                guard var info = source.toInfo() else { return nil }
                let disabled = disabledSourceKeys.contains(info.sourceId)
                if !includeDisabled && disabled {
                    return nil
                }
                info.disabled = disabled
                info.externalInfo = sourceById[info.sourceId]
                info.unavailableReason = unavailableSourceReasons[info.sourceId]
                return info
            }
        if sorted {
            infos.sort { lhs, rhs in
                let languageOrder = SourceLanguage.compare(lhs.languages, rhs.languages)
                if languageOrder != .orderedSame {
                    return languageOrder == .orderedAscending
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }
        return infos
    }

    func getLoadedSources(sorted: Bool = false) async -> [AidokuRunner.Source] {
        await waitForSourcesLoad()
        if sorted {
            return sourcesByKey.values
                .sorted { lhs, rhs in
                    let languageOrder = SourceLanguage.compare(lhs.languages, rhs.languages)
                    if languageOrder != .orderedSame {
                        return languageOrder == .orderedAscending
                    }
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
        } else {
            return Array(sourcesByKey.values)
        }
    }

    func getSourceLists() async -> [SourceList] {
        await waitForSourceListsLoad()
        return sourceListStates.values
            .compactMap {
                guard case let .loaded(sourceList) = $0 else { return nil }
                return sourceList
            }
            .sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
    }

    func getSourceListURLs() -> Set<URL> {
        sourceListURLs
    }

    func getLoadedSourceLists() async -> [URL: SourceList] {
        sourceListStates.reduce(into: [URL: SourceList]()) { result, item in
            guard case let .loaded(sourceList) = item.value else {
                return
            }
            result[item.key] = sourceList
        }
    }

    func getMissingSourceLists() async -> Set<URL> {
        sourceListURLs.filter {
            if case .unavailable = sourceListStates[$0] {
                true
            } else {
                false
            }
        }
    }

    func getSourceLanguages() -> Set<String> {
        sourceLanguageCodes
    }

    func getSourceListLanguages() -> Set<String> {
        sourceListLanguageCodes
    }

    func source(for key: String) async -> AidokuRunner.Source? {
        await waitForSourcesLoad()
        return sourcesByKey[key]
    }
}

// MARK: - Source Management
extension SourceManager {
    func missingExternalSourceKeys(in keys: Set<String>) async -> Set<String> {
        let installedKeys: Set<String> = await CoreDataManager.shared.container.performBackgroundTask { context in
            Set(CoreDataManager.shared.getSources(context: context).compactMap(\.id))
        }
        return keys.subtracting(installedKeys)
    }

    func installExternalSources(keys: Set<String>) async -> (AsyncStream<String>, Int)? {
        guard
            !keys.isEmpty,
            let appVersionString = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
                else {
            return nil
        }

        let missingKeys = await missingExternalSourceKeys(in: keys)
        guard !missingKeys.isEmpty else { return nil }

        let (stream, continuation) = AsyncStream<String>.makeStream()

        let appVersion = SemanticVersion(appVersionString)
        var sourcesByKey: [String: ExternalSourceInfo] = [:]

        for state in sourceListStates.values {
            guard case let .loaded(sourceList) = state else { continue }

            for source in sourceList.sources where missingKeys.contains(source.id) && source.fileURL != nil {
                // check version availability
                if let minAppVersion = source.minAppVersion {
                    let minAppVersion = SemanticVersion(minAppVersion)
                    if minAppVersion > appVersion {
                        continue
                    }
                }
                if let maxAppVersion = source.maxAppVersion {
                    let maxAppVersion = SemanticVersion(maxAppVersion)
                    if maxAppVersion < appVersion {
                        continue
                    }
                }
                if let existing = sourcesByKey[source.id] {
                    if source.version > existing.version {
                        sourcesByKey[source.id] = source
                    }
                } else {
                    sourcesByKey[source.id] = source
                }
            }
        }

        let sources = missingKeys.sorted().compactMap { sourcesByKey[$0] }

        Task {
            // Downloads are independent; overlap a few instead of installing strictly one by one.
            await withTaskGroup(of: Void.self) { group in
                for (index, source) in sources.enumerated() {
                    guard let url = source.fileURL else { continue }
                    if index >= 4 { await group.next() }
                    group.addTask {
                        if await self.importSource(from: url) != nil {
                            continuation.yield(source.id)
                        }
                    }
                }
            }
            continuation.finish()
        }

        return (stream, sources.count)
    }

    func importSource(from url: URL) async -> AidokuRunner.Source? {
        do { return try await importSourceValidated(from: url) }
        catch {
            LogManager.logger.error("Failed to import source: \(error)")
            return nil
        }
    }

    /// Interactive import callers retain the typed rejection, including unsupported id/version.
    func importSourceValidated(from url: URL) async throws -> AidokuRunner.Source? {
        // Imported sources must be registered after the initial load, or they won't be openable.
        await waitForSourcesLoad()

        // download and unzip source aix
        guard let temporaryDirectory = FileManager.default.createTemporaryDirectory() else { return nil }
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        var secured = false
        var downloadedFile: URL?
        defer { if let downloadedFile { try? FileManager.default.removeItem(at: downloadedFile) } }
        var fileUrl = url
        if !fileUrl.isFileURL {
            do {
                let (location, _) = try await SourceNetwork.shared.download(for: URLRequest.from(url))
                fileUrl = location
                downloadedFile = location
            } catch {
                LogManager.logger.error("Failed to download source from \(url.absoluteString): \(error)")
                return nil
            }
        } else {
            secured = url.startAccessingSecurityScopedResource()
        }
        defer {
            if secured {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let extracted = temporaryDirectory.appendingPathComponent("package", isDirectory: true)
        do {
            // Unzip off the actor so other source calls are not blocked; cancellation still reaches the extractor.
            let extraction = Task.detached { [fileUrl] in try SourcePackageExtractor.extract(fileUrl, to: extracted) }
            try await withTaskCancellationHandler { try await extraction.value } onCancel: { extraction.cancel() }
        } catch {
            LogManager.logger.error("Failed to unarchive source package: \(error)")
            return nil
        }

        // Read the staged manifest; the runner must own only the final installed location.
        let payload = extracted.appendingPathComponent("Payload")
        let sourceKey: String
        do {
            try Task.checkCancellation()
            sourceKey = try SourcePackageExtractor.sourceKey(at: payload)
        } catch {
            LogManager.logger.error("Failed to load source: \(error)")
            throw error
        }

        // ensure source key is valid
        guard isValidSourceKey(sourceKey) else {
            LogManager.logger.error("Invalid source key: \(sourceKey)")
            return nil
        }

        // Preserve the installed package until both initialization and persistence succeed.
        guard !clearingSources, importingSourceKeys.insert(sourceKey).inserted else { return nil }
        sourceLoadOwnership.invalidate(sourceKey: sourceKey)
        defer { finishSourceMutation(sourceKey) }
        Self.directory.createDirectory()
        let destination = Self.directory.appendingPathComponent(sourceKey)
        let backup = Self.directory.appendingPathComponent(".import-backup-" + UUID().uuidString)
        var backedUp = false
        var movedPayload = false
        var committed = false
        defer {
            if committed {
                if backedUp { try? FileManager.default.removeItem(at: backup) }
            } else {
                if movedPayload { try? FileManager.default.removeItem(at: destination) }
                if backedUp {
                    do { try FileManager.default.moveItem(at: backup, to: destination) }
                    catch { LogManager.logger.error("Failed to restore source package; backup retained: \(error)") }
                }
            }
        }
        do {
            if destination.exists {
                try FileManager.default.moveItem(at: destination, to: backup)
                backedUp = true
            }
            try FileManager.default.moveItem(at: payload, to: destination)
            movedPayload = true
        } catch {
            LogManager.logger.error("Failed to unarchive source package: \(error)")
            return nil
        }
        try? FileManager.default.removeItem(at: temporaryDirectory)

        // Initialize once at the final location. A failure restores the previous package.
        let result: AidokuRunner.Source
        let legacySource: Source?
        do {
            result = try await AidokuRunner.Source(key: sourceKey, url: destination)
            legacySource = nil
        } catch {
            // Packages for the 0.6 source API run on the legacy runtime.
            guard let source = try? Source(from: destination) else {
                LogManager.logger.error("Failed to load moved source: \(error)")
                throw error
            }
            legacySource = source
            result = .legacy(source: source)
        }
        guard result.key == sourceKey else {
            LogManager.logger.error("Source key does not match its manifest: \(sourceKey)")
            return nil
        }

        // remove old source version (on update) and add new version to coredata
        let installedSource = sourcesByKey[sourceKey]

        let saved = await CoreDataManager.shared.container.performBackgroundTask { [result] context in
            CoreDataManager.shared.removeSource(key: sourceKey, context: context)
            CoreDataManager.shared.createSource(source: result, context: context)
            return context.saveLogging("Failed to save imported source")
        }
        guard saved else { return nil }
        committed = true

        // if there was a breaking change, prompt for migration
        if
            let installedVersion = installedSource?.version,
            let breakingChangeVersion = result.config?.breakingChangeVersion,
            installedVersion < breakingChangeVersion
        {
            Task { @MainActor in
                UIApplication.shared.appDelegate?.handleSourceMigration(source: result)
            }
        }

        if let legacySource {
            Task {
                _ = try? await legacySource.getFilters()
            }
        }

        unavailableSourceReasons.removeValue(forKey: result.key)
        if disabledSourceKeys.contains(result.key) {
            sourcesByKey.removeValue(forKey: result.key)
        } else {
            sourcesByKey[result.key] = result
        }
        loadSourceLanguages()
        await publishSourceState()
        if disabledSourceKeys.contains(result.key) {
            notifySourcesUnloaded(keys: [result.key])
        } else {
            notifySourcesLoaded(keys: [result.key])
        }

        return result
    }

    enum CustomSourceKind {
        case demo
        case local
        case komga(ServerConfig)
        case kavita(ServerConfig)
        case suwayomi(ServerConfig)

        struct ServerConfig {
            let name: String
            let server: URL
            var username: String?
            var password: String?
        }
    }

    @discardableResult
    func createCustomSource(_ kind: CustomSourceKind) async -> String? {
        let config: CustomSourceConfig
        switch kind {
            case .local:
                config = CustomSourceConfig.local
            case .demo:
                config = CustomSourceConfig.demo
            case .komga(let serverConfig), .kavita(let serverConfig), .suwayomi(let serverConfig):
                let name = serverConfig.name
                let server = serverConfig.server
                let username = serverConfig.username
                let password = serverConfig.password

                let keyPrefix = switch kind {
                    case .komga: KomgaSourceRunner.sourceKeyPrefix
                    case .kavita: KavitaSourceRunner.sourceKeyPrefix
                    case .suwayomi: SuwayomiSourceRunner.sourceKeyPrefix
                    case .local, .demo: unreachable()
                }
                let nameEncoded = name.lowercased().replacingOccurrences(of: " ", with: "-")
                var key = "\(keyPrefix).\(nameEncoded)"

                // make sure key is unique
                var counter = 1
                while sourcesByKey[key] != nil || disabledSourceKeys.contains(key) || importingSourceKeys.contains(key) {
                    key = "\(keyPrefix).\(nameEncoded)-\(counter)"
                    counter += 1
                }

                let configValues = CustomSourceConfig.KeyNameServer(key: key, name: name, server: server.absoluteString)
                config = switch kind {
                    case .komga: CustomSourceConfig.komga(configValues)
                    case .kavita: CustomSourceConfig.kavita(configValues)
                    case .suwayomi: CustomSourceConfig.suwayomi(configValues)
                    case .local, .demo: unreachable()
                }

                // register details
                var url = server.absoluteString
                if url.last == "/" {
                    url.removeLast()
                }
                UserDefaults.standard.setValue(url, forKey: "\(key).server")
                if username != nil || password != nil {
                    UserDefaults.standard.setValue("logged_in", forKey: "\(key).login")
                }
                if let username {
                    UserDefaults.standard.setValue(username, forKey: "\(key).login.username")
                }
                if let password {
                    UserDefaults.standard.setValue(password, forKey: "\(key).login.password")
                }
        }
        let source = config.toSource()
        await waitForImports(sourceKey: source.key)
        importingSourceKeys.insert(source.key)
        sourceLoadOwnership.invalidate(sourceKey: source.key)
        let ticket = sourceLoadOwnership.capture(sourceKey: source.key)
        defer { finishSourceMutation(source.key) }

        // Publish only after persistence succeeds, so failed registration can be retried.
        let saved = await CoreDataManager.shared.container.performBackgroundTask { context in
            let result = CoreDataManager.shared.getSource(key: source.key, context: context)
                ?? CoreDataManager.shared.createSource(source: source, context: context)
            result.customSource = config.encode() as NSObject
            return context.saveLogging("Failed to save custom source", rollback: false)
        }
        guard saved else { return nil }

        if source.key == LocalSourceRunner.sourceKey {
            UserDefaults.standard.set(true, forKey: Self.localDefaultRegistrationKey)
        }
        guard sourceLoadOwnership.isCurrent(ticket, sourceKey: source.key) else { return source.key }
        if source.key == LocalSourceRunner.sourceKey {
            disabledSourceKeys.remove(source.key)
            AppSettings.browse.disabledSources.set(disabledSourceKeys)
        }
        guard !disabledSourceKeys.contains(source.key) else { return source.key }
        sourcesByKey[source.key] = source
        loadSourceLanguages()

        await publishSourceState()
        guard sourceLoadOwnership.isCurrent(ticket, sourceKey: source.key), !disabledSourceKeys.contains(source.key) else { return source.key }
        notifySourcesLoaded(keys: [source.key])

        return source.key
    }

    func updateCustomSource(key: String, config: CustomSourceConfig, updateSourceList: Bool = false) async {
        await waitForImports(sourceKey: key)
        importingSourceKeys.insert(key)
        sourceLoadOwnership.invalidate(sourceKey: key)
        let ticket = sourceLoadOwnership.capture(sourceKey: key)
        defer { finishSourceMutation(key) }
        let newDbSource: SourceObjectData? = await CoreDataManager.shared.container.performBackgroundTask { context in
            let source = CoreDataManager.shared.getSource(key: key, context: context)
            source?.customSource = config.encode() as NSObject
            return context.saveLogging("Failed to save custom source") ? source?.toData() : nil
        }
        if updateSourceList, let newSource = await newDbSource?.toNewSource(),
           sourceLoadOwnership.isCurrent(ticket, sourceKey: newSource.key), !disabledSourceKeys.contains(key) {
            sourcesByKey[newSource.key] = newSource
            loadSourceLanguages()
            await publishSourceState()
            guard sourceLoadOwnership.isCurrent(ticket, sourceKey: newSource.key), !disabledSourceKeys.contains(key) else { return }
            notifySourcesLoaded(keys: [newSource.key])
        }
    }

    private func finishSourceMutation(_ sourceKey: String) {
        sourceLoadOwnership.invalidate(sourceKey: sourceKey)
        importingSourceKeys.remove(sourceKey)
        resumeImportWaiters()
    }

    private func resumeImportWaiters() {
        let waiters = importWaiters
        importWaiters = []
        waiters.forEach { $0.resume() }
    }

    private func waitForImports(sourceKey: String? = nil) async {
        while clearingSources || (sourceKey.map({ importingSourceKeys.contains($0) }) ?? !importingSourceKeys.isEmpty) {
            await withCheckedContinuation { importWaiters.append($0) }
        }
    }

    func clearSources() async {
        await waitForImports()
        clearingSources = true
        sourceLoadOwnership.invalidateAll()
        defer {
            sourceLoadOwnership.invalidateAll()
            clearingSources = false
            resumeImportWaiters()
        }
        UserDefaults.standard.set(true, forKey: Self.localDefaultRegistrationKey)
        let savedObjects: [SourceObjectData]? = await CoreDataManager.shared.container.performBackgroundTask { context in
            let objects = CoreDataManager.shared.getSources(context: context).map { $0.toData() }

            CoreDataManager.shared.clearSources(context: context)
            return context.saveLogging("Failed to clear sources") ? objects : nil
        }

        guard let objects = savedObjects else { return }
        var sourceKeys: [String] = []
        sourceKeys.reserveCapacity(objects.count)

        for object in objects {
            sourceKeys.append(object.id)

            removeSettings(from: object.id)
            await removeEnhancedTrackerItems(for: object.id)

            // remove from filesystem
            if let path = object.path {
                let url = FileManager.default.applicationSupportDirectory.appendingPathComponent(path)
                url.removeItem()
            }
        }

        // remove pinned and disabled sources
        AppSettings.browse.pinnedList.reset()
        AppSettings.browse.disabledSources.reset()

        sourcesByKey = [:]
        unavailableSourceReasons = [:]
        disabledSourceKeys = []
        sourceLanguageCodes = []

        await publishSourceState()
        notifySourcesUnloaded(keys: sourceKeys)
    }

    func remove(sourceKey: String, skipUpdateNotification: Bool = false) async {
        await waitForImports(sourceKey: sourceKey)
        importingSourceKeys.insert(sourceKey)
        sourceLoadOwnership.invalidate(sourceKey: sourceKey)
        defer { finishSourceMutation(sourceKey) }
        if sourceKey == LocalSourceRunner.sourceKey {
            UserDefaults.standard.set(true, forKey: Self.localDefaultRegistrationKey)
        }
        let data: SourceObjectData? = await CoreDataManager.shared.container.performBackgroundTask { context in
            let data = CoreDataManager.shared.getSource(key: sourceKey, context: context)?.toData()
            if data != nil {
                CoreDataManager.shared.removeSource(key: sourceKey, context: context)
                guard context.saveLogging("Failed to remove source") else { return nil }
            }
            return data
        }
        guard let data else { return }

        if let path = data.path {
            let url = FileManager.default.applicationSupportDirectory.appendingPathComponent(path)
            try? FileManager.default.removeItem(at: url)
        }

        sourcesByKey.removeValue(forKey: sourceKey)
        unavailableSourceReasons.removeValue(forKey: sourceKey)
        removeSettings(from: sourceKey)
        unpin(sourceKey: sourceKey, skipUpdateNotification: true)
        if disabledSourceKeys.remove(sourceKey) != nil {
            AppSettings.browse.disabledSources.set(disabledSourceKeys)
        }
        loadSourceLanguages()
        await removeEnhancedTrackerItems(for: sourceKey)

        // Batch callers suppress only the browse refresh; consumers must still see the unload.
        await publishSourceState()
        notifySourcesUnloaded(keys: [sourceKey], skipUpdateNotification: skipUpdateNotification)
    }

    nonisolated func removeSettings(from sourceKey: String) {
        let userDefaults = UserDefaults.standard
        let keys = userDefaults.dictionaryRepresentation().keys

        for key in keys where key == sourceKey || key.hasPrefix(sourceKey + ".") {
            userDefaults.removeObject(forKey: key)
        }
    }

    private func removeEnhancedTrackerItems(for sourceKey: String) async {
        if sourceKey.hasPrefix(KomgaSourceRunner.sourceKeyPrefix) {
            await TrackerManager.komga.removeTrackItems(sourceKey: sourceKey)
        } else if sourceKey.hasPrefix(KavitaSourceRunner.sourceKeyPrefix) {
            await TrackerManager.kavita.removeTrackItems(sourceKey: sourceKey)
        } else if sourceKey.hasPrefix(SuwayomiSourceRunner.sourceKeyPrefix) {
            await TrackerManager.suwayomi.removeTrackItems(sourceKey: sourceKey)
        }
    }
}

// MARK: Pinned Sources
extension SourceManager {
    /// Gets a list of pinned sources.
    func getPinned() -> [AidokuRunner.Source] {
        AppSettings.browse.pinnedList.get()
            .compactMap { sourcesByKey[$0] }
    }

    // Pin a source in browse tab.
    nonisolated func pin(sourceKey: String) {
        var pinnedList = AppSettings.browse.pinnedList.get()
        if !pinnedList.contains(sourceKey) {
            pinnedList.append(sourceKey)
            AppSettings.browse.pinnedList.set(pinnedList)
            NotificationCenter.default.post(name: .updateSourceList, object: nil)
        }
    }

    // Unpin a source in browse tab.
    nonisolated func unpin(sourceKey: String, skipUpdateNotification: Bool = false) {
        var pinnedList = AppSettings.browse.pinnedList.get()
        if let index = pinnedList.firstIndex(of: sourceKey) {
            pinnedList.remove(at: index)
            AppSettings.browse.pinnedList.set(pinnedList)
            if !skipUpdateNotification {
                NotificationCenter.default.post(name: .updateSourceList, object: nil)
            }
        }
    }
}

// MARK: Disabled Sources
extension SourceManager {
    func disable(sourceKey: String) async {
        let (inserted, _) = disabledSourceKeys.insert(sourceKey)
        if inserted {
            sourceLoadOwnership.invalidate(sourceKey: sourceKey)
            AppSettings.browse.disabledSources.set(disabledSourceKeys)
            sourcesByKey.removeValue(forKey: sourceKey)
            loadSourceLanguages()
            await publishSourceState()
            notifySourcesUnloaded(keys: [sourceKey])
        }
    }

    func enable(sourceKey: String, skipUpdateNotification: Bool = false) async {
        await waitForImports(sourceKey: sourceKey)
        let removed = disabledSourceKeys.remove(sourceKey) != nil
        if removed {
            sourceLoadOwnership.invalidate(sourceKey: sourceKey)
            let ticket = sourceLoadOwnership.capture(sourceKey: sourceKey)
            AppSettings.browse.disabledSources.set(disabledSourceKeys)
            let object: SourceObjectData? = await CoreDataManager.shared.container.performBackgroundTask { context in
                CoreDataManager.shared.getSource(key: sourceKey, context: context)?.toData()
            }
            do {
                guard let object, let source = try await object.loadNewSource() else {
                    await markUnavailable(sourceKey, ticket: ticket, error: nil, skipUpdateNotification: skipUpdateNotification)
                    return
                }
                guard object.id == sourceKey,
                      sourceLoadOwnership.isCurrent(ticket, sourceKey: source.key), !disabledSourceKeys.contains(sourceKey) else { return }
                sourcesByKey[source.key] = source
                unavailableSourceReasons.removeValue(forKey: sourceKey)
                sourceLoadOwnership.invalidate(sourceKey: sourceKey)
                let committedTicket = sourceLoadOwnership.capture(sourceKey: sourceKey)
                loadSourceLanguages()
                await publishSourceState()
                guard sourceLoadOwnership.isCurrent(committedTicket, sourceKey: sourceKey), !disabledSourceKeys.contains(sourceKey) else { return }
                notifySourcesLoaded(keys: [source.key], skipUpdateNotification: skipUpdateNotification)
            } catch {
                await markUnavailable(sourceKey, ticket: ticket, error: error, skipUpdateNotification: skipUpdateNotification)
            }
        }
    }

    /// Publishes a failed enable unless a newer mutation or disable superseded it.
    private func markUnavailable(
        _ sourceKey: String, ticket: SourceLoadOwnership.SourceTicket, error: Error?, skipUpdateNotification: Bool
    ) async {
        func isCurrent() -> Bool { sourceLoadOwnership.isCurrent(ticket, sourceKey: sourceKey) && !disabledSourceKeys.contains(sourceKey) }
        guard isCurrent() else { return }
        unavailableSourceReasons[sourceKey] = error?.aidokuDescription() ?? NSLocalizedString("SOURCE_IMPORT_FAIL_TEXT")
        LogManager.logger.error("Failed to load source \(sourceKey): \(error.map { "\($0)" } ?? "no package")")
        await publishSourceState()
        guard isCurrent() else { return }
        notifySourcesUnloaded(keys: [sourceKey], skipUpdateNotification: skipUpdateNotification)
    }

    // checks if a source key matches ^[A-Za-z0-9.\-]+$ and doesn't use a reserved prefix
    private nonisolated func isValidSourceKey(_ sourceKey: String) -> Bool {
        guard !sourceKey.isEmpty else {
            return false
        }

        let allowedCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-"))
        let allCharactersValid = sourceKey.unicodeScalars.allSatisfy { allowedCharacters.contains($0) }
        guard allCharactersValid else {
            return false
        }

        let reservedPrefixes = [
            "local",
            KomgaSourceRunner.sourceKeyPrefix,
            KavitaSourceRunner.sourceKeyPrefix,
            SuwayomiSourceRunner.sourceKeyPrefix
        ] // built-in sources
            + BackupManager.allowedSettingsPrefixes
            + BackupManager.excludedSettingsPrefixes
        let usesReservedPrefix = reservedPrefixes.contains(where: { sourceKey.hasPrefix($0) })
        guard !usesReservedPrefix else {
            return false
        }

        return true
    }
}

// MARK: - Source List Management
extension SourceManager {
    func addSourceList(url: URL, allowUnavailable: Bool = false) async -> Bool {
        guard !sourceListURLs.contains(url) else {
            return false
        }

        let result = await loadSourceList(url: url)
        if !allowUnavailable && result == nil {
            return false
        }

        sourceListURLs.insert(url)
        AppSettings.browse.sourceLists.set(sourceListURLs)

        if let result {
            sourceListStates[url] = .loaded(result)
            for source in result.sources {
                if let sourceLanguages = source.languages {
                    sourceListLanguageCodes.formUnion(sourceLanguages)
                } else if let sourceLang = source.lang {
                    sourceListLanguageCodes.insert(sourceLang)
                }
            }
        } else {
            sourceListStates[url] = .unavailable
        }

        NotificationCenter.default.post(name: .updateSourceLists, object: nil)

        return true
    }

    func removeSourceList(url: URL) async {
        sourceListStates.removeValue(forKey: url)
        sourceListURLs.remove(url)
        AppSettings.browse.sourceLists.set(sourceListURLs)
        await loadSourceListLanguages()
        NotificationCenter.default.post(name: .updateSourceLists, object: nil)
    }

    func clearSourceLists() async {
        loadSourceListsTask?.cancel()
        loadSourceListsTask = nil
        sourceListLoadGeneration += 1
        sourceListLoadFinished = true
        finishSourceListStreams()
        sourceListStates = [:]
        sourceListURLs = []
        sourceListLanguageCodes = []
        AppSettings.browse.sourceLists.reset()
        NotificationCenter.default.post(name: .updateSourceLists, object: nil)
    }
}

// MARK: Language Loading
extension SourceManager {
    private func loadSourceListLanguages() async {
        var languages = Set<String>()
        for state in sourceListStates.values {
            guard case let .loaded(sourceList) = state else { continue }
            for source in sourceList.sources {
                if let sourceLanguages = source.languages {
                    languages.formUnion(sourceLanguages)
                } else if let sourceLanguage = source.lang {
                    languages.insert(sourceLanguage)
                }
            }
        }
        sourceListLanguageCodes = languages
    }

    private func loadSourceLanguages() {
        var languages = Set<String>()
        for source in sourcesByKey.values {
            languages.formUnion(source.languages)
        }
        sourceLanguageCodes = languages
    }
}

// MARK: Notifications
extension SourceManager {
    private func publishSourceState() async {
        publicationRevision += 1
        await MainActor.run { [publicationRevision, sourcesByKey, disabledSourceKeys] in
            store.update(
                revision: publicationRevision,
                sourcesByKey: sourcesByKey,
                disabledSourceKeys: disabledSourceKeys
            )
        }
    }

    private func notifySourcesLoaded(keys: some Sequence<String>, skipUpdateNotification: Bool = false) {
        for sourceKey in keys {
            NotificationCenter.default.post(name: .sourceLoaded, object: sourceKey)
        }
        if !skipUpdateNotification {
            NotificationCenter.default.post(name: .updateSourceList, object: nil)
        }
    }

    private func notifySourcesUnloaded(keys: some Sequence<String>, skipUpdateNotification: Bool = false) {
        for sourceKey in keys {
            NotificationCenter.default.post(name: .sourceUnloaded, object: sourceKey)
        }
        if !skipUpdateNotification {
            NotificationCenter.default.post(name: .updateSourceList, object: nil)
        }
    }

    private func notifySourceListsLoaded() {
        NotificationCenter.default.post(name: .updateSourceLists, object: nil)
    }
}

private extension NSManagedObjectContext {
    /// Saves, logging `failure` (and rolling back by default) when the save fails.
    func saveLogging(_ failure: String, rollback: Bool = true) -> Bool {
        do {
            try save()
            return true
        } catch {
            if rollback { self.rollback() }
            LogManager.logger.error("\(failure): \(error)")
            return false
        }
    }
}
