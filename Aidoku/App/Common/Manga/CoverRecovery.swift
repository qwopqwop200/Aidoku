//
//  CoverRecovery.swift
//  Aidoku (iOS)
//
//  Created by neldra on 5/24/26.
//

import AidokuRunner
import Foundation
import Nuke

enum CoverRecovery {
    private static let staleStatusCodes: Set<Int> = [403, 404, 410]

    private static let coordinator = CoverRecoveryCoordinator()

    static func shouldRecover(from error: Error) -> Bool {
        guard
            let pipelineError = error as? ImagePipeline.Error,
            case let .dataLoadingFailed(loadingError) = pipelineError,
            let dataErr = loadingError as? DataLoader.Error,
            case let .statusCodeUnacceptable(code) = dataErr
        else {
            return false
        }
        return staleStatusCodes.contains(code)
    }

    static func recover(from error: Error, identifier: MangaIdentifier, failedURL: URL? = nil) async -> URL? {
        guard shouldRecover(from: error) else { return nil }
        return await coordinator.recover(identifier: identifier, failedURL: failedURL) { await resetCover(identifier) }
    }

    // Never auto-replace a cover the user explicitly customized.
    private static func resetCover(_ identifier: MangaIdentifier) async -> URL? {
        let stub = AidokuRunner.Manga(sourceKey: identifier.sourceKey, key: identifier.mangaKey, title: "")
        let hasEditedCover = await CoreDataManager.shared.container.performBackgroundTask {
            CoreDataManager.shared.hasEditedKey(mangaId: identifier, key: .cover, context: $0)
        }
        guard
            !hasEditedCover,
            let newCover = await MangaManager.shared.resetCover(manga: stub),
            let url = URL(string: newCover)
        else {
            return nil
        }
        return url
    }
}

/// Shares the recovery result so a cancelled cell cannot discard one another cell needs.
actor CoverRecoveryCoordinator {
    private struct Key: Hashable { let identifier: MangaIdentifier; let failedURL: URL? }
    private struct Entry { let failedURL: URL?; let value: URL?; let expires: Date; let serial: UInt64 }
    private var pending: [Key: Task<URL?, Never>] = [:]
    private var completed: [MangaIdentifier: Entry] = [:]
    private var serial: UInt64 = 0
    private let capacity = 128

    func recover(identifier: MangaIdentifier, failedURL: URL?, operation: @escaping @Sendable () async -> URL?) async -> URL? {
        guard !Task.isCancelled else { return nil }
        let key = Key(identifier: identifier, failedURL: failedURL)
        if let entry = completed[identifier], entry.expires > Date() {
            // A failing recovered URL must not loop; retry only after the cooldown.
            if failedURL != nil, entry.value == failedURL { return nil }
            if entry.failedURL == failedURL { return entry.value }
        }
        if let task = pending[key] { return await task.value }
        let task = Task {
            let value = await operation()
            return value == failedURL ? nil : value
        }
        pending[key] = task
        let value = await task.value
        pending[key] = nil
        serial &+= 1
        completed[identifier] = Entry(failedURL: failedURL, value: value, expires: Date().addingTimeInterval(value == nil ? 5 : 30), serial: serial)
        while completed.count > capacity, let oldest = completed.min(by: { $0.value.serial < $1.value.serial })?.key {
            completed.removeValue(forKey: oldest)
        }
        return value == failedURL ? nil : value
    }
}
