//
//  TrackerManager.swift
//  Aidoku
//
//  Created by Skitty on 6/14/22.
//

import AidokuRunner
import CoreData
import Foundation

/// An interface to interact with title tracking services.
actor TrackerManager {
    /// The shared tracker mangaer instance.
    static let shared = TrackerManager()

    /// An instance of the Komga tracker.
    static let komga = KomgaTracker()
    /// An instance of the Komga tracker.
    static let kavita = KavitaTracker()
    /// An instance of the Suwayomi tracker.
    static let suwayomi = SuwayomiTracker()
    /// An instance of the AniList tracker.
    static let anilist = AniListTracker()
    /// An instance of the MyAnimeList tracker.
    static let myanimelist = MyAnimeListTracker()
    /// An instance of the MangaBaka tracker.
    static let mangabaka = MangaBakaTracker()
    /// An instance of the Shikimori tracker.
    static let shikimori = ShikimoriTracker()
    /// An instance of the Bangumi tracker.
    static let bangumi = BangumiTracker()

    /// An array of the available trackers.
    static let trackers: [Tracker] = [komga, kavita, suwayomi, anilist, myanimelist, mangabaka, shikimori, bangumi]

    /// A boolean indicating if there is a tracker that is currently logged in.
    static var hasAvailableTrackers: Bool {
        Self.trackers.filter { !($0 is EnhancedTracker) }.contains { $0.isLoggedIn }
    }

    /// Get the instance of the tracker with the specified id.
    static func getTracker(id: String) -> Tracker? {
        Self.trackers.first { $0.id == id }
    }

    struct TrackingState: Codable {
        var pendingPageUpdates: [PageTrackUpdate] = []

        @discardableResult
        mutating func finishBatch(_ batch: [PageTrackUpdate], failures: Set<PageTrackUpdate>) -> [PageTrackUpdate] {
            let attempted = Set(batch)
            var retries: [PageTrackUpdate] = []
            pendingPageUpdates = pendingPageUpdates.compactMap { update in
                guard attempted.contains(update) else { return update }
                guard failures.contains(update) else { return nil }
                var retry = update
                retry.failCount += 1
                retries.append(retry)
                return retry
            }
            return retries
        }
    }
    private var pendingByKey: [PageTrackUpdate.Key: PageTrackUpdate] = [:]
    private var trackingState: TrackingState {
        didSet { pendingByKey = Dictionary(trackingState.pendingPageUpdates.map { ($0.key, $0) }, uniquingKeysWith: { _, last in last }) }
    }
    private var pageUpdateTask: Task<(), Never>?

    private let defaults: UserDefaults
    private let trackerResolver: @Sendable (String) -> Tracker?
    func waitForPendingPageUpdates() async { await pageUpdateTask?.value }

    init(defaults: UserDefaults = .standard,
         trackerResolver: @escaping @Sendable (String) -> Tracker? = { TrackerManager.getTracker(id: $0) }) {
        self.defaults = defaults
        self.trackerResolver = trackerResolver
        self.trackingState = defaults.data(forKey: "Tracker.pageTrackingState")
            .flatMap { try? JSONDecoder().decode(TrackingState.self, from: $0) } ?? .init()
        pendingByKey = Dictionary(trackingState.pendingPageUpdates.map { ($0.key, $0) }, uniquingKeysWith: { _, last in last })
    }

    /// Send chapter read update to logged in trackers.
    func setCompleted(mangaId: MangaIdentifier, chapter: AidokuRunner.Chapter, skipTracker: Tracker? = nil) async {
        let chapterNum = chapter.chapterNumber
        let volumeNum = chapter.volumeNumber.flatMap(Self.wholeTrackingNumber)
        let chapterAsVolume = chapterNum.flatMap(Self.wholeTrackingNumber)
        guard chapterNum != nil || volumeNum != nil else { return }

        let key = "Manga.chapterDisplayMode.\(mangaId)"
        let displayMode = ChapterTitleDisplayMode(rawValue: UserDefaults.standard.integer(forKey: key)) ?? .default

        let trackItems: [TrackItem] = await CoreDataManager.shared.container.performBackgroundTask { @Sendable context in
            CoreDataManager.shared.getTracks(mangaId: mangaId, context: context).map { $0.toItem() }
        }

        for item in trackItems {
            guard
                skipTracker?.id != item.trackerId,
                let tracker = Self.getTracker(id: item.trackerId),
                !(tracker is PageTracker),
                let state = try? await tracker.getState(trackId: item.id)
            else { continue }

            // Check if we need to update based on chapter display mode
            var shouldUpdate = false
            if displayMode == .chapter {
                // Chapter mode: check chapter progress, or volume progress if no chapter
                let hasChapterProgress = chapterNum != nil && (state.lastReadChapter ?? 0) < chapterNum!
                let hasVolumeProgress = volumeNum != nil && (state.lastReadChapter ?? 0) < Float(volumeNum!)
                shouldUpdate = hasChapterProgress || hasVolumeProgress
            } else if displayMode == .volume {
                // Volume mode: check volume progress, or chapter progress if no volume
                let hasChapterProgress = chapterAsVolume.map { (state.lastReadVolume ?? 0) < $0 } ?? false
                let hasVolumeProgress = volumeNum != nil && (state.lastReadVolume ?? 0) < volumeNum!
                shouldUpdate = hasChapterProgress || hasVolumeProgress
            } else {
                // Default mode: check both chapter and volume progress
                let hasChapterProgress = chapterNum != nil && (state.lastReadChapter ?? 0) < chapterNum!
                let hasVolumeProgress = volumeNum != nil && (state.lastReadVolume ?? 0) < volumeNum!
                shouldUpdate = hasChapterProgress || hasVolumeProgress
            }
            guard shouldUpdate else { continue }

            var update = TrackUpdate()

            // update last read chapter and volume based on mode
            if displayMode == .chapter {
                // chapter mode: only update chapter, don't update volume
                if let chapterNum, chapterNum > 0 {
                    let newChapterNumber = Self.applyChapterOffset(
                        to: chapterNum,
                        offset: item.chapterOffset,
                        maxChapters: state.totalChapters
                    )
                    if state.lastReadChapter ?? 0 < newChapterNumber {
                        update.lastReadChapter = newChapterNumber
                    }
                } else if let volumeNum {
                    // no chapter metadata, use volume number as chapter
                    let chapterFromVolume = Self.applyChapterOffset(
                        to: Float(volumeNum),
                        offset: item.chapterOffset,
                        maxChapters: state.totalChapters
                    )
                    if chapterFromVolume > state.lastReadChapter ?? 0 {
                        update.lastReadChapter = chapterFromVolume
                    }
                }
            } else if displayMode == .volume {
                // volume mode: only update volume, don't update chapter
                if let volumeNum, volumeNum > 0 && state.lastReadVolume ?? 0 < volumeNum {
                    update.lastReadVolume = volumeNum
                } else if let volumeFromChapter = chapterAsVolume {
                    // no volume metadata, use chapter number as volume
                    if volumeFromChapter > state.lastReadVolume ?? 0 {
                        update.lastReadVolume = volumeFromChapter
                    }
                }
            } else {
                // default mode: update both chapter and volume if available
                if let chapterNum, chapterNum > 0 {
                    let newChapterNumber = Self.applyChapterOffset(
                        to: chapterNum,
                        offset: item.chapterOffset,
                        maxChapters: state.totalChapters
                    )
                    if state.lastReadChapter ?? 0 < newChapterNumber {
                        update.lastReadChapter = newChapterNumber
                    }
                }
                if let volumeNum, volumeNum > 0 && state.lastReadVolume ?? 0 < volumeNum {
                    update.lastReadVolume = volumeNum
                }
            }

            // update reading state
            let readLastChapter = if
                chapterNum != nil,
                let totalChapters = state.totalChapters,
                let lastReadChapter = update.lastReadChapter ?? state.lastReadChapter
            {
                Self.wholeTrackingNumber(lastReadChapter) == totalChapters
            } else if (chapterNum == nil || displayMode == .volume) && update.lastReadVolume != nil {
                update.lastReadVolume == state.totalVolumes
            } else {
                false
            }
            if readLastChapter {
                if state.finishReadDate == nil {
                    update.finishReadDate = Date()
                }
                update.status = .completed
            } else if state.status != .reading && state.status != .rereading {
                // if there's no start date, and the status is planning or null, set it to current date
                if state.startReadDate == nil && (state.status == nil || state.status == .planning) {
                    update.startReadDate = Date()
                }
                update.status = state.status == .completed ? .rereading : .reading
            }

            do {
                try await tracker.update(trackId: item.id, update: update)
            } catch {
                LogManager.logger.error("Failed to set tracker chapter as completed (\(tracker.id)): \(error)")
            }
        }
    }

    /// Set the page progress for trackers that support it.
    func setProgress(mangaId: MangaIdentifier, chapter: AidokuRunner.Chapter, progress: ChapterReadProgress) async {
        await setProgress(mangaId: mangaId, chapters: [chapter], progress: progress)
    }

    func setProgress(mangaId: MangaIdentifier, chapters: [AidokuRunner.Chapter], progress: ChapterReadProgress) async {
        guard !chapters.isEmpty else { return }
        let trackItems: [TrackItem] = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getTracks(
                mangaId: mangaId,
                context: context
            ).map { $0.toItem() }
        }

        var newUpdates: [PageTrackUpdate] = []

        for item in trackItems {
            guard let tracker = trackerResolver(item.trackerId) as? PageTracker else {
                continue
            }
            for chapter in chapters {
                newUpdates.append(.init(
                    trackerId: tracker.id,
                    trackId: item.id,
                    chapterId: .init(
                        sourceKey: mangaId.sourceKey,
                        mangaKey: mangaId.mangaKey,
                        chapterKey: chapter.key
                    ),
                    progress: progress
                ))
            }
        }

        // Reading an unrelated title must not consume another link's pending retry attempts.
        guard !newUpdates.isEmpty else { return }
        queuePageUpdates(newUpdates)
        await processPendingUpdates()
    }

    /// Register a new track item to a manga and save to the data store.
    @discardableResult
    func register(tracker: Tracker, manga: AidokuRunner.Manga, item: TrackSearchItem) async -> Bool {
        let mangaId = manga.identifier
        guard tracker.canRegister(mangaId: mangaId) else { return false }
        let (highestReadNumber, earliestReadDate) = await CoreDataManager.shared.container.performBackgroundTask { context in
            (
                CoreDataManager.shared.getHighestReadNumber(
                    mangaId: mangaId,
                    context: context
                ),
                CoreDataManager.shared.getEarliestReadDate(
                    mangaId: mangaId,
                    context: context
                )
            )
        }
        do {
            let id = try await tracker.register(
                trackId: item.id,
                highestChapterRead: highestReadNumber,
                earliestReadDate: earliestReadDate
            )
            guard tracker.canRegister(mangaId: mangaId), !Task.isCancelled else { return false }
            let trackItem = TrackItem(
                id: id ?? item.id,
                trackerId: tracker.id,
                mangaId: mangaId,
                title: item.title ?? manga.title,
                chapterOffset: 0
            )
            try await TrackerManager.shared.saveTrackItem(item: trackItem)

            // Sync progress from tracker if enabled or is enhanced tracker
            if AppSettings.tracking.autoSyncFromTracker.get() || (tracker is EnhancedTracker) || (tracker is PageTracker) {
                await syncProgressFromTracker(tracker: tracker, trackItem: trackItem, manga: manga)
            } else {
                await MainActor.run { NotificationCenter.default.post(name: .syncTrackItem, object: trackItem) }
            }
        } catch {
            LogManager.logger.error("Failed to register tracker \(tracker.id): \(error)")
            return false
        }
        return true
    }

    /// Saves a TrackItem to the data store.
    private func saveTrackItem(item: TrackItem) async throws {
        try await CoreDataManager.shared.container.performBackgroundTask { @Sendable context in
            CoreDataManager.shared.createTrack(
                id: item.id,
                trackerId: item.trackerId,
                mangaId: item.mangaId,
                title: item.title,
                chapterOffset: item.chapterOffset,
                context: context
            )
            do {
                try context.save()
            } catch {
                context.rollback()
                throw error
            }
        }
        // Observers (TrackerListView, MangaDetailsHeaderView) touch the view context and SwiftUI state.
        await MainActor.run {
            NotificationCenter.default.post(name: .updateTrackers, object: nil)
            NotificationCenter.default.post(name: .trackItemAdded, object: item)
        }
    }

    /// Removes the TrackItem from the data store.
    func removeTrackItem(item: TrackItem) async {
        await CoreDataManager.shared.container.performBackgroundTask { @Sendable context in
            self.removeTrackItem(item: item, context: context)
        }
        await MainActor.run { NotificationCenter.default.post(name: .updateTrackers, object: nil) }
    }

    /// Sets the chapter offset for a track item.
    func setTrackChapterOffset(item: TrackItem, chapterOffset: Int) async {
        await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.setTrackChapterOffset(
                trackerId: item.trackerId,
                mangaId: item.mangaId,
                chapterOffset: chapterOffset,
                context: context
            )
            do {
                try context.save()
            } catch {
                LogManager.logger.error("TrackManager.setTrackChapterOffset(item:chapterOffset:): \(error)")
            }
        }
        await MainActor.run { NotificationCenter.default.post(name: .updateTrackers, object: nil) }
    }

    nonisolated func removeTrackItem(item: TrackItem, context: NSManagedObjectContext) {
        CoreDataManager.shared.removeTrack(
            trackerId: item.trackerId,
            mangaId: item.mangaId,
            context: context
        )
        do {
            try context.save()
        } catch {
            LogManager.logger.error("TrackManager.removeTrackItem(item:): \(error)")
        }
    }

    /// Checks if a manga is being tracked
    @MainActor
    func isTracking(mangaId: MangaIdentifier) -> Bool {
        CoreDataManager.shared.hasTrack(mangaId: mangaId)
    }

    /// Checks if there is a tracker that can be added to the given manga.
    func hasAvailableTrackers(mangaId: MangaIdentifier) async -> Bool {
        for tracker in Self.trackers {
            let canRegister = tracker.canRegister(mangaId: mangaId)
            if canRegister {
                return true
            }
        }
        return false
    }

    /// Page trackers have already supplied their merged chapter histories when a title opens.
    func syncTitleTrackerProgress(manga: AidokuRunner.Manga, chapters: [AidokuRunner.Chapter]) async {
        let trackItems = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getTracks(mangaId: manga.identifier, context: context).map { $0.toItem() }
        }
        for item in trackItems {
            guard let tracker = trackerResolver(item.trackerId), !(tracker is PageTracker) else { continue }
            await syncProgressFromTracker(tracker: tracker, trackItem: item, manga: manga, chapters: chapters)
        }
    }

    /// Sync progress from tracker to local history.
    func syncProgressFromTracker(
        tracker: Tracker,
        trackItem: TrackItem,
        manga: AidokuRunner.Manga,
        chapters: [AidokuRunner.Chapter]? = nil
    ) async {
        if tracker is PageTracker {
            await syncPageTrackerHistory(
                tracker: tracker,
                manga: manga,
                chapters: chapters
            )
        } else {
            let chaptersToMark = await getChaptersToSyncProgressFromTracker(
                tracker: tracker,
                trackItem: trackItem,
                manga: manga,
                chapters: chapters
            )
            if !chaptersToMark.isEmpty {
                await HistoryManager.shared.addHistory(
                    mangaId: manga.identifier,
                    chapters: chaptersToMark,
                    skipTracker: tracker
                )
            }
        }
    }

    /// Sync progress with all linked trackers that support page progress.
    func syncPageTrackerHistory(
        tracker: Tracker? = nil,
        manga: AidokuRunner.Manga,
        chapters: [AidokuRunner.Chapter]? = nil
    ) async {
        let chapters = if let chapters {
            chapters
        } else {
            await getChapters(manga: manga)
        }
        guard !chapters.isEmpty else { return }

        // fetch remote history from linked page trackers
        var result: [String: ChapterReadProgress] = [:]

        let (pageLinks, originalHistory) = await CoreDataManager.shared.container.performBackgroundTask { [trackerResolver] context in
            let links = CoreDataManager.shared.getTracks(mangaId: manga.identifier, context: context).compactMap { link -> (String, PageTracker)? in
                guard let id = link.trackerId, let target = trackerResolver(id) as? PageTracker,
                      tracker == nil || target.id == tracker?.id else { return nil }
                return (link.id ?? "", target)
            }
            guard !links.isEmpty else { return (links, nil as [String: TrackerHistorySnapshot]?) }
            let request = HistoryObject.fetchRequest()
            request.predicate = NSPredicate(format: "sourceId == %@ AND mangaId == %@", manga.sourceKey, manga.key)
            let snapshots = (try? context.fetch(request)).map { histories in
                Dictionary(histories.map { ($0.chapterId, TrackerHistorySnapshot($0)) }, uniquingKeysWith: { first, _ in first })
            }
            return (links, snapshots)
        }
        guard let originalHistory else { return }

        for (trackID, targetTracker) in pageLinks {
            do {
                let batchProgress = try await targetTracker.getProgress(trackId: trackID, chapters: chapters)
                if result.isEmpty {
                    result = batchProgress
                } else {
                    // merge with the existing progress map, keeping newest
                    for (chapterKey, progress) in batchProgress {
                        if let existing = result[chapterKey] {
                            // replace if the new date is higher, otherwise keep existing
                            if let existingDate = existing.date, let newDate = progress.date {
                                if newDate > existingDate {
                                    result[chapterKey] = progress
                                }
                            }
                        } else {
                            result[chapterKey] = progress
                        }
                    }
                }
            } catch {
                LogManager.logger.error("Failed to get tracker progress (\(targetTracker.id)): \(error)")
            }
        }

        guard !result.isEmpty else { return }

        // create local history
        let (completed, progressed) = await CoreDataManager.shared.container.performBackgroundTask { [result, originalHistory] context in
            var completed: [String] = []
            var progressed: [String: Int] = [:]

            var lastRead = Date.distantPast
            // One fetch instead of one per remote chapter.
            let request = HistoryObject.fetchRequest()
            request.predicate = NSPredicate(format: "sourceId == %@ AND mangaId == %@", manga.sourceKey, manga.key)
            let histories = Dictionary(((try? context.fetch(request)) ?? []).map { ($0.chapterId, $0) }, uniquingKeysWith: { first, _ in first })

            for (chapterKey, progress) in result {
                let chapterId = ChapterIdentifier(
                    sourceKey: manga.sourceKey,
                    mangaKey: manga.key,
                    chapterKey: chapterKey
                )
                let existingHistory = histories[chapterKey]
                if progress.date == nil, existingHistory.map(TrackerHistorySnapshot.init) != originalHistory[chapterKey] {
                    // An undated response cannot establish that it is newer than
                    // reading/completion/deletion that happened during the fetch.
                    continue
                }
                if let existingDate = existingHistory?.dateRead, let newDate = progress.date, newDate <= existingDate {
                    // don't update if the existing history is newer than the tracker history
                    continue
                }
                // mark chapters as read
                if progress.completed {
                    if !(existingHistory?.completed ?? false) {
                        completed.append(chapterKey)
                        let readDate = progress.date ?? Date.now
                        lastRead = readDate > lastRead ? readDate : lastRead
                        CoreDataManager.shared.setCompleted(
                            chapterIds: [chapterId],
                            date: progress.date ?? Date(),
                            context: context
                        )
                    }
                } else if progress.page != 0 {
                    progressed[chapterKey] = progress.page
                    let readDate = progress.date ?? Date.now
                    lastRead = readDate > lastRead ? readDate : lastRead
                    CoreDataManager.shared.setProgress(
                        progress.page,
                        chapterId: chapterId,
                        dateRead: readDate,
                        completed: false,
                        context: context
                    )
                }
            }

            // mark manga as read only if history was updated
            if !completed.isEmpty || !progressed.isEmpty {
                CoreDataManager.shared.setRead(
                    mangaId: manga.identifier,
                    date: lastRead,
                    context: context
                )
            }

            try? context.save()

            return (completed, progressed)
        }

        // post notifications to update ui
        if !completed.isEmpty {
            NotificationCenter.default.post(
                name: .historyAdded,
                object: completed.map {
                    ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: $0)
                }
            )
        }
        for (chapterKey, page) in progressed {
            NotificationCenter.default.post(
                name: .historySet,
                object: (
                    ChapterIdentifier(
                        sourceKey: manga.sourceKey,
                        mangaKey: manga.key,
                        chapterKey: chapterKey
                    ),
                    page
                )
            )
        }
    }

    /// Add all applicable enhanced trackers to a given manga.
    func bindEnhancedTrackers(manga: AidokuRunner.Manga) async {
        for tracker in Self.trackers where tracker is EnhancedTracker {
            if tracker.canRegister(mangaId: manga.identifier) {
                let isTracking = await CoreDataManager.shared.container.performBackgroundTask { context in
                    CoreDataManager.shared.hasTrack(
                        trackerId: tracker.id,
                        mangaId: manga.identifier,
                        context: context
                    )
                }
                guard !isTracking else { continue }
                do {
                    let items = try await tracker.search(for: manga, includeNsfw: true)
                    guard let item = items.first else {
                        LogManager.logger.error("Unable to find track item from tracker \(tracker.id)")
                        continue
                    }
                    await TrackerManager.shared.register(tracker: tracker, manga: manga, item: item)
                } catch {
                    LogManager.logger.error("Unable to find track item from tracker \(tracker.id): \(error)")
                }
            }
        }
    }
}

extension TrackerManager {
    /// Source metadata is untrusted; Float-to-Int conversion must not trap.
    static func wholeTrackingNumber(_ number: Float) -> Int? {
        Int(exactly: floor(number))
    }

    static func applyChapterOffset(to chapter: Float, offset: Int, maxChapters: Int?) -> Float {
        var adjusted = chapter + Float(offset)
        adjusted = max(0, adjusted)
        if let maxChapters {
            adjusted = min(adjusted, Float(maxChapters))
        }
        return adjusted
    }
}

extension TrackerManager {
    private func getChapters(manga: AidokuRunner.Manga) async -> [AidokuRunner.Chapter] {
        let inLibrary = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.hasLibraryManga(mangaId: manga.identifier, context: context)
        }
        if inLibrary {
            // load data from db
            return await CoreDataManager.shared.container.performBackgroundTask { context in
                CoreDataManager.shared.getChapters(
                    mangaId: manga.identifier,
                    context: context
                ).map {
                    $0.toNewChapter()
                }
            }
        } else {
            return (try? await SourceManager.shared.source(for: manga.sourceKey)?.getMangaUpdate(
                manga: manga,
                needsDetails: false,
                needsChapters: true
            ).chapters) ?? []
        }
    }

    func getChaptersToSyncProgressFromTracker(
        tracker: Tracker,
        trackItem: TrackItem,
        manga: AidokuRunner.Manga,
        chapters: [AidokuRunner.Chapter]? = nil,
        currentHighestRead: Float? = nil
    ) async -> [AidokuRunner.Chapter] {
        guard
            let state = try? await tracker.getState(trackId: trackItem.id),
            case let trackerLastReadChapter = state.lastReadChapter,
            case let trackerLastReadVolume = state.lastReadVolume,
            (trackerLastReadChapter ?? 0) > 0 || (trackerLastReadVolume ?? 0) > 0
        else {
            return []
        }

        let chapters = if let chapters {
            chapters
        } else {
            await getChapters(manga: manga)
        }
        guard !chapters.isEmpty else { return [] }

        let currentHighestRead = if let currentHighestRead {
            currentHighestRead
        } else {
            await CoreDataManager.shared.container.performBackgroundTask { context in
                CoreDataManager.shared.getHighestReadNumber(
                    mangaId: manga.identifier,
                    context: context
                ) ?? 0
            }
        }

        // Check for display mode
        let key = "Manga.chapterDisplayMode.\(manga.identifier)"
        let displayMode = ChapterTitleDisplayMode(rawValue: UserDefaults.standard.integer(forKey: key)) ?? .default

        var chaptersToMark: [AidokuRunner.Chapter] = []

        // Determine what to sync based on tracker progress and forced mode
        if displayMode == .chapter {
            // Forced chapter mode: sync chapter progress
            if let trackerLastReadChapter {
                let offsetTrackerLastReadChapter = Self.applyChapterOffset(
                    to: trackerLastReadChapter,
                    offset: -trackItem.chapterOffset,
                    maxChapters: state.totalChapters
                )
                if offsetTrackerLastReadChapter > currentHighestRead {
                    chaptersToMark = chapters.filter { ($0.chapterNumber ?? $0.volumeNumber ?? 0) <= offsetTrackerLastReadChapter }
                }
            }
        } else if displayMode == .volume {
            // Forced volume mode: sync volume progress
            if let trackerLastReadVolume, trackerLastReadVolume > 0 && Float(trackerLastReadVolume) > currentHighestRead {
                chaptersToMark = chapters.filter { ($0.volumeNumber ?? $0.chapterNumber ?? 0) <= Float(trackerLastReadVolume) }
            }
        } else {
            // Default mode: sync both chapter and volume progress
            var checkedForChapters = false
            if let trackerLastReadChapter {
                let offsetTrackerLastReadChapter = Self.applyChapterOffset(
                    to: trackerLastReadChapter,
                    offset: -trackItem.chapterOffset,
                    maxChapters: state.totalChapters
                )
                if offsetTrackerLastReadChapter > currentHighestRead {
                    // find all chapters with a chapter number less than or equal to the last tracker chapter
                    chaptersToMark = chapters.filter {
                        // floor the chapter number so partial chapters are marked (e.g. 10.1 and 10.2 will be marked if the tracker is at 10)
                        if let chapter = $0.chapterNumber, floor(chapter) <= offsetTrackerLastReadChapter {
                            true
                        } else {
                            false
                        }
                    }
                    checkedForChapters = true
                }
            }
            // otherwise, if we didn't find any chapters, try using the volume number instead
            // note: ignores the case where we skipped checking chapters due to currentHighestRead <= trackerLastReadChapter (#753)
            let foundNoChapters = checkedForChapters && chaptersToMark.isEmpty
            if let trackerLastReadVolume, trackerLastReadVolume > 0 && (foundNoChapters || trackerLastReadChapter == nil) {
                // find all chapters with a volume number less than or equal to the last tracker volume
                chaptersToMark = chapters.filter {
                    if let volume = $0.volumeNumber, volume <= Float(trackerLastReadVolume) {
                        true
                    } else {
                        false
                    }
                }
            }
        }

        return chaptersToMark
    }
}

// MARK: Tracking State
extension TrackerManager {
    func processPendingUpdates() async {
        guard !trackingState.pendingPageUpdates.isEmpty else { return }

        if let pageUpdateTask {
            await pageUpdateTask.value
            if trackingState.pendingPageUpdates.contains(where: { $0.failCount == 0 }) {
                await processPendingUpdates()
            }
            return
        }

        let sent = trackingState.pendingPageUpdates
        pageUpdateTask = Task {
            var stillPending: [PageTrackUpdate] = []
            var successes = 0

            // Updates have distinct keys (one per chapter), so send them a few at a time instead of serially.
            for start in stride(from: 0, to: sent.count, by: 4) {
                await withTaskGroup(of: (PageTrackUpdate?, Bool).self) { group in
                    for update in sent[start..<min(start + 4, sent.count)] {
                        group.addTask { await self.sendPageUpdate(update) }
                    }
                    for await (failed, recovered) in group {
                        if let failed { stillPending.append(failed) }
                        if recovered { successes += 1 }
                    }
                }
            }

            if successes > 0 {
                LogManager.logger.info("Processed \(successes) previously failed page tracker update\(successes > 1 ? "s" : "")")
            }

            trackingState.pendingPageUpdates = PageTrackUpdate.reconcile(
                pending: trackingState.pendingPageUpdates, sent: sent, failed: stillPending
            )
            savePageTrackingState()
            pageUpdateTask = nil
        }
    }

    /// Returns the update to retry, if any, and whether a previously failed update went through.
    private func sendPageUpdate(_ update: PageTrackUpdate) async -> (PageTrackUpdate?, Bool) {
        var update = update
        guard let tracker = trackerResolver(update.trackerId) as? PageTracker else {
            return (nil, false) // tracker no longer exists, remove the update
        }
        guard await isCurrentLink(update, tracker: tracker), pendingByKey[update.key] == update else { return (nil, false) }
        do {
            try await tracker.setProgress(
                trackId: update.trackId,
                chapterId: update.chapterId,
                progress: update.progress
            )
            return (nil, update.failCount > 0)
        } catch {
            LogManager.logger.error("Failed to set tracker progress (\(tracker.id)): \(error)")
            update.failCount += 1
            if update.failCount >= 3 {
                LogManager.logger.warn("Removing failed page update after 3 attempts: \(update)")
                return (nil, false) // remove update after three failed attempts (initial + two retries)
            }
            return (await isCurrentLink(update, tracker: tracker) ? update : nil, false)
        }
    }

    private func isCurrentLink(_ update: PageTrackUpdate, tracker: Tracker) async -> Bool {
        let mangaId = MangaIdentifier(sourceKey: update.chapterId.sourceKey, mangaKey: update.chapterId.mangaKey)
        let linked = await CoreDataManager.shared.container.performBackgroundTask { context in
            CoreDataManager.shared.getTrack(trackerId: update.trackerId, mangaId: mangaId, context: context)?.id == update.trackId
        }
        return linked && tracker.canRegister(mangaId: mangaId)
    }

    private func savePageTrackingState() {
        let data = try? JSONEncoder().encode(trackingState)
        if let data {
            defaults.set(data, forKey: "Tracker.pageTrackingState")
        }
    }

    private func queuePageUpdates(_ updates: [PageTrackUpdate]) {
        trackingState.pendingPageUpdates = PageTrackUpdate.merging(pending: trackingState.pendingPageUpdates, updates: updates)
        savePageTrackingState()
    }
}

private struct TrackerHistorySnapshot: Equatable, Sendable {
    let objectID: String
    let date: Date?
    let progress: Int16
    let completed: Bool
    init(_ history: HistoryObject) {
        objectID = history.objectID.uriRepresentation().absoluteString
        date = history.dateRead
        progress = history.progress
        completed = history.completed
    }
}
