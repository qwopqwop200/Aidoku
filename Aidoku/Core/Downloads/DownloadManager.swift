//
//  DownloadManager.swift
//  Aidoku
//
//  Created by Skitty on 5/2/22.
//

import AidokuRunner
import Foundation
import ZIPFoundation

/*
 File Structure:
   Downloads/
     sourceId/
       mangaId/
         chapterId/
           .metadata.json     Chapter info stored here     (title, chapter number, volume number, source order)
           001.png
           002.png
           ...
 */

// global class to manage downloads
actor DownloadManager {
    static let shared = DownloadManager()

    static let directory = FileManager.default.documentDirectory.appendingPathComponent("Downloads", isDirectory: true)

    @MainActor
    private let cache: DownloadCache = .init()
    private let queue: DownloadQueue

    // for UI
    private var downloadedMangaCache: [DownloadedMangaInfo] = []
    private var lastCacheUpdate: Date = .distantPast
    private let cacheValidityDuration: TimeInterval = 60 // 1 minute
    private var snapshotRevision: UInt64 = 0
    private var snapshotWork: (id: UUID, revision: UInt64, task: Task<[DownloadedMangaInfo], Never>)?

    init() {
        self.queue = DownloadQueue(cache: cache)
        if !Self.directory.exists {
            Self.directory.createDirectory()
        }
        Task {
            await self.queue.setOnCompletion { @Sendable in
                Task { @MainActor in
                    await self.invalidateDownloadedMangaCache()
                }
            }
        }
    }

    func loadQueueState() async {
        await queue.loadQueueState()

        // fetch loaded downloads to notify ui about
        let downloads = await queue.queue.flatMap(\.value)
        if !downloads.isEmpty {
            NotificationCenter.default.post(name: .downloadsQueued, object: downloads)
        }
    }

    func getDownloadedPages(for chapter: ChapterIdentifier) async -> [AidokuRunner.Page] {
        guard cache.isSafe(chapter: chapter) else { return [] }
        let directory = cache.directory(for: chapter)

        let archiveURL = directory.appendingPathExtension("cbz")
        if archiveURL.exists {
            return LocalFileManager.shared.readPages(from: archiveURL)
        } else {
            var descriptionFiles: [URL] = []

            var pages = directory.contents
                .sorted {
                    $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                }
                .compactMap { url -> AidokuRunner.Page? in
                    guard !url.lastPathComponent.hasPrefix(".") else {
                        return nil
                    }
                    if LocalFileManager.allowedTextExtensions.contains(url.pathExtension.lowercased()) {
                        // add description file to list
                        if url.lastPathComponent.hasSuffix("desc.txt") {
                            descriptionFiles.append(url)
                            return nil
                        }
                        // otherwise, load file as text
                        let text: String? = try? String(contentsOf: url)
                        guard let text else { return nil }
                        return AidokuRunner.Page(content: .text(text))
                    } else if LocalFileManager.allowedImageExtensions.contains(url.pathExtension.lowercased()) {
                        // load file as image
                        return AidokuRunner.Page(content: .url(url: url, context: nil))
                    } else {
                        return nil
                    }
                }

            // load descriptions from files
            for descriptionFile in descriptionFiles {
                guard
                    let index = descriptionFile
                        .deletingPathExtension()
                        .lastPathComponent
                        .split(separator: ".", maxSplits: 1)
                        .first
                        .flatMap({ Int($0) }),
                    index > 0,
                    index <= pages.count
                else { continue }
                pages[index - 1].hasDescription = true
                pages[index - 1].description = try? String(contentsOf: descriptionFile)
            }

            return pages
        }
    }

    @MainActor
    func isChapterDownloaded(chapter: ChapterIdentifier) -> Bool {
        cache.isChapterDownloaded(identifier: chapter)
    }

    @MainActor
    func hasDownloadedChapter(from identifier: MangaIdentifier) -> Bool {
        cache.hasDownloadedChapter(from: identifier)
    }

    func downloadsCount(for identifier: MangaIdentifier) -> Int {
        guard cache.isSafe(manga: identifier) else { return 0 }
        return cache.directory(for: identifier)
            .contents
            .filter { ($0.isDirectory || $0.pathExtension == "cbz") && !$0.lastPathComponent.hasPrefix(".tmp") }
            .count
    }

    func hasQueuedDownloads() async -> Bool {
        await queue.hasQueuedDownloads()
    }

    // Existence checks come first: the identity check rescans the manga folder and most chapters have no files.
    nonisolated func getDownloadStatus(for chapter: ChapterIdentifier) -> DownloadStatus {
        let status = unverifiedDownloadStatus(for: chapter)
        return status == .none || cache.isSafe(chapter: chapter) ? status : .none
    }

    /// Batch variant: verifies each manga's stored identities once, not once per chapter.
    nonisolated func getDownloadStatuses(for chapters: [ChapterIdentifier]) -> [ChapterIdentifier: DownloadStatus] {
        let statuses = chapters.map { ($0, unverifiedDownloadStatus(for: $0)) }
        let safe = cache.safeChapters(statuses.filter { $0.1 != .none }.map(\.0))
        return Dictionary(statuses.map { ($0, safe.contains($0) ? $1 : .none) }, uniquingKeysWith: { first, _ in first })
    }

    private nonisolated func unverifiedDownloadStatus(for chapter: ChapterIdentifier) -> DownloadStatus {
        let chapterDirectory = cache.directory(for: chapter)
        if chapterDirectory.exists || chapterDirectory.appendingPathExtension("cbz").exists {
            return .finished
        } else {
            let tmpDirectory = cache.tmpDirectory(for: chapter)
            if tmpDirectory.exists {
                return cache.hasFailureMarker(inTmpDirectory: tmpDirectory) ? .failed : .queued
            } else {
                return .none
            }
        }
    }

    nonisolated func getMangaDirectoryUrl(identifier: MangaIdentifier) -> URL? {
        guard cache.isSafe(manga: identifier) else { return nil }
        let path = cache.directory(for: identifier).path
        return URL(string: "shareddocuments://\(path)")
    }

    func getCompressedFile(for chapter: ChapterIdentifier) -> URL? {
        guard cache.isSafe(chapter: chapter) else { return nil }
        let chapterDirectory = cache.directory(for: chapter)
        let chapterFile = chapterDirectory.appendingPathExtension("cbz")
        if chapterFile.exists {
            return chapterFile
        }
        // otherwise we can compress it ourselves
        let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + chapterFile.lastPathComponent)
        do {
            try FileManager.default.zipItem(at: chapterDirectory, to: tmpFile, shouldKeepParent: false)
            return tmpFile
        } catch {
            tmpFile.removeItem()
            return nil
        }
    }
}

// MARK: File Management

extension DownloadManager {
    private func chapters(for manga: AidokuRunner.Manga) async -> [AidokuRunner.Chapter] {
        if let chapters = manga.chapters {
            return chapters
        }
        return await CoreDataManager.shared.getChapters(mangaId: manga.identifier).map { $0.toNew() }
    }

    /// Download all chapters for a manga.
    func downloadAll(manga: AidokuRunner.Manga) async {
        let allChapters = await chapters(for: manga)

        var chaptersToDownload: [AidokuRunner.Chapter] = []

        for chapter in allChapters {
            guard !chapter.locked else { continue }
            let identifier = ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: chapter.key)
            let downloaded = await isChapterDownloaded(chapter: identifier)
            if !downloaded {
                chaptersToDownload.append(chapter)
            }
        }

        await download(manga: manga, chapters: chaptersToDownload.reversed())
    }

    /// Download unread chapters for a manga.
    func downloadUnread(manga: AidokuRunner.Manga, limit: Int? = nil) async {
        if let limit, limit <= 0 { return }

        let readingHistory = await CoreDataManager.shared.getReadingHistory(mangaId: manga.identifier)
        let allChapters = await chapters(for: manga)
        let queuedDownloads = await queue.queue[manga.sourceKey] ?? []
        let queuedChapters = Set(queuedDownloads.map(\.chapterIdentifier))

        var chaptersToDownload: [AidokuRunner.Chapter] = []

        for chapter in allChapters.reversed() {
            guard !chapter.locked else { continue }
            let isUnread = readingHistory[chapter.key] == nil || readingHistory[chapter.key]?.page != -1
            guard isUnread else { continue }
            let identifier = ChapterIdentifier(sourceKey: manga.sourceKey, mangaKey: manga.key, chapterKey: chapter.key)
            guard !queuedChapters.contains(identifier) else { continue }
            let downloaded = await isChapterDownloaded(chapter: identifier)
            if !downloaded {
                chaptersToDownload.append(chapter)
                if let limit, chaptersToDownload.count >= limit { break }
            }
        }

        await download(manga: manga, chapters: chaptersToDownload)
    }

    /// Download given chapters from a manga.
    func download(manga: AidokuRunner.Manga, chapters: [AidokuRunner.Chapter], translatesImages: Bool = false) async {
        let downloads = await queue.add(chapters: chapters, manga: manga, autoStart: true, translatesImages: translatesImages)
        NotificationCenter.default.post(
            name: .downloadsQueued,
            object: downloads
        )
        // Invalidate cache since new downloads may affect the list
        invalidateDownloadedMangaCache()
    }

    /// Remove downloads for specified chapters.
    func delete(chapters: [ChapterIdentifier]) async {
        await queue.cancelDownloads(for: chapters)
        // One identity scan per manga; per-chapter checks reopened every sibling archive.
        let safeChapters = cache.safeChapters(chapters)
        for chapter in chapters {
            guard safeChapters.contains(chapter) else { continue }
            let directory = cache.directory(for: chapter)
            let archiveURL = directory.appendingPathExtension("cbz")
            let tmpDirectory = cache.tmpDirectory(for: chapter)

            if directory.exists || archiveURL.exists || tmpDirectory.exists {
                directory.removeItem()
                archiveURL.removeItem()
                tmpDirectory.removeItem()
                await cache.remove(chapter: chapter)

                // check if all chapters have been removed (then remove manga directory)
                let manga = chapter.mangaIdentifier
                if Self.pruneEmptyMangaDirectory(cache.directory(for: manga)) {
                    _ = Self.posix(cache.directory(sourceKey: manga.sourceKey)) { Darwin.rmdir($0) }
                    NotificationCenter.default.post(name: .downloadsRemoved, object: manga)
                } else {
                    NotificationCenter.default.post(name: .downloadRemoved, object: chapter)
                }
            }
        }
        // Invalidate cache for UI
        invalidateDownloadedMangaCache()
    }

    /// Removes the directory only if it holds no chapters; never deletes recursively.
    nonisolated static func pruneEmptyMangaDirectory(_ directory: URL) -> Bool {
        do {
            let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])
            for entry in entries {
                let values = try entry.resourceValues(forKeys: [.isDirectoryKey])
                guard values.isDirectory == false, entry.pathExtension.lowercased() != "cbz" else { return false }
            }
            for entry in entries {
                // unlink cannot erase a directory that replaces a listed file.
                guard Self.posix(entry, { Darwin.unlink($0) }) else { return false }
            }
            // rmdir is atomic with respect to newly created child entries.
            return Self.posix(directory) { Darwin.rmdir($0) }
        } catch {
            return false
        }
    }

    private nonisolated static func posix(_ url: URL, _ call: (UnsafePointer<CChar>) -> Int32) -> Bool {
        url.withUnsafeFileSystemRepresentation { path in path.map { call($0) == 0 } ?? false }
    }

    /// Remove all downloads from a manga.
    func deleteChapters(for manga: MangaIdentifier) async {
        guard cache.isSafe(manga: manga) else { return }
        await queue.cancelDownloads(for: manga)
        cache.directory(for: manga).removeItem()
        await cache.remove(manga: manga)

        // remove source directory if there are no more manga folders
        _ = Self.posix(cache.directory(sourceKey: manga.sourceKey)) { Darwin.rmdir($0) }

        NotificationCenter.default.post(name: .downloadsRemoved, object: manga)
        // Invalidate cache for UI
        invalidateDownloadedMangaCache()
    }

    /// Remove all downloads.
    func deleteAll() async {
        await queue.cancelAll()
        await cache.removeAll()
        invalidateDownloadedMangaCache()
        NotificationCenter.default.post(name: .downloadsRemoved, object: nil)
    }
}

// MARK: Queue Control

extension DownloadManager {
    func isQueuePaused() async -> Bool {
        !(await queue.isRunning())
    }

    func getDownloadQueue() async -> [String: [Download]] {
        await queue.queue
    }

    func setWifiAvailable(_ available: Bool) async {
        await queue.setWifiAvailable(available)
        invalidateDownloadedMangaCache()
    }

    func applicationDidEnterBackground() async {
        await queue.applicationDidEnterBackground()
    }

    func applicationDidBecomeActive() async {
        await queue.applicationDidBecomeActive()
    }

    func pauseDownloads() async {
        await queue.pause()
        NotificationCenter.default.post(name: .downloadsPaused, object: nil)
        // Invalidate cache since paused state may affect display
        invalidateDownloadedMangaCache()
    }

    func resumeDownloads() async {
        await queue.resume()
        NotificationCenter.default.post(name: .downloadsResumed, object: nil)
        // Invalidate cache since resumed state may affect display
        invalidateDownloadedMangaCache()
    }

    func cancelDownload(for chapter: ChapterIdentifier) async {
        await queue.cancelDownload(for: chapter)
        // Invalidate cache since cancelled downloads may affect display
        invalidateDownloadedMangaCache()
    }

    func cancelDownloads(for chapters: [ChapterIdentifier] = []) async {
        if chapters.isEmpty {
            await queue.cancelAll()
        } else {
            await queue.cancelDownloads(for: chapters)
        }
        // Invalidate cache since cancelled downloads may affect display
        invalidateDownloadedMangaCache()
    }

    func onProgress(for chapter: ChapterIdentifier, block: @Sendable @escaping (Int, Int) -> Void) async {
        await queue.onProgress(for: chapter, block: block)
    }

    func removeProgressBlock(for chapter: ChapterIdentifier) async {
        await queue.removeProgressBlock(for: chapter)
    }

    // One actor hop for a whole library instead of one round trip per title.
    func downloadsCounts(for identifiers: [MangaIdentifier]) -> [MangaIdentifier: Int] {
        var counts: [MangaIdentifier: Int] = [:]
        for identifier in identifiers where !Task.isCancelled {
            counts[identifier] = downloadsCount(for: identifier)
        }
        return counts
    }
}

// MARK: - Downloads UI Support
extension DownloadManager {
    /// Get all downloaded manga with metadata from CoreData if available
    func getAllDownloadedManga() async -> [DownloadedMangaInfo] {
        while true {
            if Date().timeIntervalSince(lastCacheUpdate) < cacheValidityDuration {
                return downloadedMangaCache
            }
            let work = snapshotWork ?? (UUID(), snapshotRevision, Task { await scanDownloadedManga() })
            snapshotWork = work
            let result = await work.task.value
            if snapshotWork?.id == work.id { snapshotWork = nil }
            // A mutation during the scan makes its result stale; scan again.
            guard work.revision == snapshotRevision else {
                if Task.isCancelled { return downloadedMangaCache }
                continue
            }
            downloadedMangaCache = result
            lastCacheUpdate = Date()
            return result
        }
    }

    private func scanDownloadedManga() async -> [DownloadedMangaInfo] {
        var downloadedManga: [DownloadedMangaInfo] = []

        // Ensure downloads directory exists
        guard Self.directory.exists else {
            return []
        }

        // Scan source directories
        let sourceDirectories = Self.directory.contents.filter { $0.isDirectory }

        for sourceDirectory in sourceDirectories {
            let sourceId = sourceDirectory.lastPathComponent
            let mangaDirectories = sourceDirectory.contents.filter { $0.isDirectory }

            for mangaDirectory in mangaDirectories {
                let mangaId = mangaDirectory.lastPathComponent

                // Count chapters and calculate total size, including from failed downloads
                let chapterDirectories = mangaDirectory.contentsIncludingHidden.filter {
                    guard $0.isDirectory || $0.pathExtension == "cbz" else { return false }
                    guard $0.lastPathComponent.hasPrefix(DownloadCache.tmpDirectoryPrefix) else { return true }
                    return cache.hasFailureMarker(inTmpDirectory: $0)
                }

                guard !chapterDirectories.isEmpty else { continue }

                let totalSize = await calculateDirectorySize(mangaDirectory, includingHidden: true)
                let chapterCount = chapterDirectories.count
                let pageCount = chapterDirectories.reduce(0) { $0 + DownloadedChapterFile.pageCount(in: $1) }
                let coverFile = mangaDirectory.appendingPathComponent("cover.png")
                let localCoverUrl = coverFile.exists ? coverFile.absoluteString : nil

                // Try to load metadata from the manga directory first
                let firstComicInfo = findComicInfo(in: mangaDirectory)
                let extraData = firstComicInfo?.extraData()

                // Fallback to CoreData only if no stored metadata exists
                let mangaMetadata = if let firstComicInfo {
                    (
                        title: firstComicInfo.series,
                        coverUrl: localCoverUrl,
                        isInLibrary: await withCheckedContinuation { continuation in
                            CoreDataManager.shared.container.performBackgroundTask { context in
                                let isInLibrary = CoreDataManager.shared.hasLibraryManga(
                                    mangaId: .init(sourceKey: sourceId, mangaKey: extraData?.mangaKey ?? mangaId),
                                    context: context
                                )
                                continuation.resume(returning: isInLibrary)
                            }
                        },
                        actualMangaId: extraData?.mangaKey ?? mangaId
                    )
                } else {
                    await withCheckedContinuation { continuation in
                        CoreDataManager.shared.container.performBackgroundTask { context in
                            // First try direct lookup with the directory name
                            var mangaObject = CoreDataManager.shared.getManga(
                                mangaId: .init(sourceKey: sourceId, mangaKey: extraData?.mangaKey ?? mangaId),
                                context: context
                            )
                            var isInLibrary = CoreDataManager.shared.hasLibraryManga(
                                mangaId: .init(sourceKey: sourceId, mangaKey: extraData?.mangaKey ?? mangaId),
                                context: context
                            )

                            // If not found, try to find a manga whose sanitized ID matches the directory name
                            if mangaObject == nil {
                                let allMangaForSource = CoreDataManager.shared.getManga(context: context)
                                    .filter { $0.sourceId == sourceId }

                                for candidateManga in allMangaForSource {
                                    let candidateId = candidateManga.id
                                    if candidateId.directoryName == mangaId {
                                        mangaObject = candidateManga
                                        isInLibrary = CoreDataManager.shared.hasLibraryManga(
                                            mangaId: .init(sourceKey: sourceId, mangaKey: candidateId),
                                            context: context
                                        )
                                        break
                                    }
                                }
                            }

                            let result = (
                                title: mangaObject?.title,
                                coverUrl: mangaObject?.cover,
                                isInLibrary: isInLibrary,
                                actualMangaId: mangaObject?.id ?? mangaId
                            )
                            continuation.resume(returning: result)
                        }
                    }
                }

                let downloadedMangaInfo = DownloadedMangaInfo(
                    sourceId: sourceId,
                    mangaId: mangaMetadata.actualMangaId, // Use the actual manga ID, not directory name
                    directoryMangaId: mangaId, // Keep directory name for file access
                    title: mangaMetadata.title,
                    coverUrl: localCoverUrl ?? mangaMetadata.coverUrl,
                    totalSize: totalSize,
                    chapterCount: chapterCount,
                    pageCount: pageCount,
                    isInLibrary: mangaMetadata.isInLibrary
                )

                downloadedManga.append(downloadedMangaInfo)
            }
        }

        // Sort by source ID, then by title/manga ID
        downloadedManga.sort { lhs, rhs in
            if lhs.sourceId != rhs.sourceId {
                return lhs.sourceId < rhs.sourceId
            }
            return lhs.displayTitle.localizedCaseInsensitiveCompare(rhs.displayTitle) == .orderedAscending
        }

        return downloadedManga
    }

    /// Get downloaded chapters for a specific manga
    func getDownloadedChapters(for identifier: MangaIdentifier) async -> [DownloadedChapterInfo] {
        guard cache.isSafe(manga: identifier) else { return [] }
        let mangaDirectory = cache.directory(for: identifier)
        guard mangaDirectory.exists else { return [] }

        let chapterDirectories = mangaDirectory.contents.filter {
            ($0.isDirectory || $0.pathExtension == "cbz") && !$0.lastPathComponent.hasPrefix(DownloadCache.tmpDirectoryPrefix)
        }
        let failedDirectories = mangaDirectory.contentsIncludingHidden.filter {
            $0.isDirectory && cache.hasFailureMarker(inTmpDirectory: $0)
        }

        var chapters: [DownloadedChapterInfo] = []
        let entries = chapterDirectories.map { ($0, false) } + failedDirectories.map { ($0, true) }

        for (chapterDirectory, failed) in entries {
            let chapterId = if failed {
                String(chapterDirectory.lastPathComponent.dropFirst(DownloadCache.tmpDirectoryPrefix.count))
            } else {
                chapterDirectory.isDirectory ? chapterDirectory.lastPathComponent : chapterDirectory.deletingPathExtension().lastPathComponent
            }
            let size = await calculateDirectorySize(chapterDirectory)

            // Get directory creation date as download date
            let attributes = try? FileManager.default.attributesOfItem(atPath: chapterDirectory.path)
            let downloadDate = attributes?[.creationDate] as? Date

            // Try to load metadata from the chapter directory
            let metadata = DownloadedChapterFile.comicInfo(in: chapterDirectory)

            let chapterInfo = DownloadedChapterInfo(
                chapterId: chapterId,
                title: metadata?.title,
                chapterNumber: metadata?.number.flatMap { Float($0) },
                volumeNumber: metadata?.volume.flatMap { Float($0) },
                size: size,
                downloadDate: downloadDate,
                failed: failed,
                chapter: metadata?.toChapter()
            )

            chapters.append(chapterInfo)
        }

        // Sort chapters by ID
        return chapters.sorted { lhs, rhs in
            // Try to sort numerically if possible, otherwise alphabetically
            if let lhsNum = Double(lhs.chapterId), let rhsNum = Double(rhs.chapterId) {
                return lhsNum < rhsNum
            }
            return lhs.chapterId.localizedStandardCompare(rhs.chapterId) == .orderedAscending
        }
    }

    /// Save chapter metadata to ComicInfo.xml.
    func saveChapterMetadata(manga: AidokuRunner.Manga, chapter: AidokuRunner.Chapter, to directory: URL) throws {
        let xml = ComicInfo.load(manga: manga, chapter: chapter).export()
        guard let data = xml.data(using: .utf8) else { return }
        do {
            let metadataURL = directory.appendingPathComponent("ComicInfo.xml")
            try data.write(to: metadataURL)
        } catch {
            LogManager.logger.error("Failed to save chapter metadata: \(error)")
            throw error
        }
    }

    /// Load metadata from manga directory.
    private func findComicInfo(in directory: URL) -> ComicInfo? {
        // check for ComicInfo.xml in any subdirectory
        for chapter in directory.contentsIncludingHidden.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            if let info = DownloadedChapterFile.comicInfo(in: chapter) { return info }
        }

        return nil
    }

    /// Calculate the total size of a directory in bytes.
    private func calculateDirectorySize(_ directory: URL, includingHidden: Bool = false) async -> Int64 {
        guard directory.exists else { return 0 }

        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                var totalSize: Int64 = 0

                if directory.isDirectory {
                    if let enumerator = FileManager.default.enumerator(
                        at: directory,
                        includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                        options: includingHidden ? [] : [.skipsHiddenFiles]
                    ) {
                        for case let fileURL as URL in enumerator {
                            do {
                                let resourceValues = try fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                                if resourceValues.isRegularFile == true {
                                    totalSize += Int64(resourceValues.fileSize ?? 0)
                                }
                            } catch {
                                // Skip files that can't be accessed
                                continue
                            }
                        }
                    }
                } else {
                    let resourceValues = try? directory.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                    if let resourceValues, resourceValues.isRegularFile == true {
                        totalSize = Int64(resourceValues.fileSize ?? 0)
                    }
                }

                continuation.resume(returning: totalSize)
            }
        }
    }

    /// Get formatted total download size string
    func getFormattedTotalDownloadedSize() async -> String {
        let totalSize = if Self.directory.exists {
            await calculateDirectorySize(Self.directory, includingHidden: true)
        } else {
            Int64(0)
        }
        return ByteCountFormatter.string(fromByteCount: totalSize, countStyle: .file)
    }

    /// Invalidate the downloaded manga cache (call when downloads are added/removed)
    func invalidateDownloadedMangaCache() {
        snapshotRevision &+= 1
        lastCacheUpdate = .distantPast
    }
}

extension DownloadManager {
    /// Check if there is any old metadata files that need migration.
    func checkForOldMetadata() -> Bool {
        for sourceDirectory in Self.directory.contents where sourceDirectory.isDirectory {
            for mangaDirectory in sourceDirectory.contents where mangaDirectory.isDirectory {
                if mangaDirectory.appendingPathComponent(".manga_metadata.json").exists {
                    return true
                }
                for chapterDirectory in mangaDirectory.contents where chapterDirectory.isDirectory {
                    if chapterDirectory.appendingPathComponent(".metadata.json").exists {
                        return true
                    }
                }
            }
        }
        return false
    }

    /// Migrate old metadata files to new format.
    func migrateOldMetadata() {
        for sourceDirectory in Self.directory.contents where sourceDirectory.isDirectory {
            for mangaDirectory in sourceDirectory.contents where mangaDirectory.isDirectory {
                let mangaMetadataUrl = mangaDirectory.appendingPathComponent(".manga_metadata.json")
                var seriesTitle: String?
                var migrationSucceeded = true
                if mangaMetadataUrl.exists {
                    if
                        let data = try? Data(contentsOf: mangaMetadataUrl),
                        let metadata = try? JSONDecoder().decode(MangaMetadata.self, from: data)
                    {
                        // save series title for chapter ComicInfo
                        seriesTitle = metadata.title
                        // save cover image data as cover.png
                        if
                            let thumbnailBase64 = metadata.thumbnailBase64,
                            let imageData = Data(base64Encoded: thumbnailBase64)
                        {
                            do { try imageData.write(to: mangaDirectory.appendingPathComponent("cover.png"), options: .atomic) }
                            catch { migrationSucceeded = false }
                        }
                    } else { migrationSucceeded = false }
                }
                for chapterDirectory in mangaDirectory.contents where chapterDirectory.isDirectory {
                    let chapterMetadataUrl = chapterDirectory.appendingPathComponent(".metadata.json")
                    if chapterMetadataUrl.exists {
                        if
                            let data = try? Data(contentsOf: chapterMetadataUrl),
                            let metadata = try? JSONDecoder().decode(ChapterMetadata.self, from: data)
                        {
                            let xml = ComicInfo(
                                title: metadata.title,
                                series: seriesTitle,
                                number: metadata.chapterNumber.flatMap { String($0) },
                                volume: metadata.volumeNumber.flatMap { Int(exactly: $0.rounded(.down)) }
                            ).export()
                            guard let data = xml.data(using: .utf8) else { migrationSucceeded = false; continue }
                            do {
                                try data.write(to: chapterDirectory.appendingPathComponent("ComicInfo.xml"), options: .atomic)
                                chapterMetadataUrl.removeItem()
                            } catch { migrationSucceeded = false }
                        } else { migrationSucceeded = false }
                    }
                }
                if migrationSucceeded { mangaMetadataUrl.removeItem() }
            }
        }
        invalidateDownloadedMangaCache()
    }

    private struct ChapterMetadata: Codable {
        let title: String?
        let chapterNumber: Float?
        let volumeNumber: Float?
        var chapter: AidokuRunner.Chapter?
    }

    private struct MangaMetadata: Codable {
        let mangaId: String?
        let title: String?
        let cover: String?
        let thumbnailBase64: String?
        let description: String?
    }
}
