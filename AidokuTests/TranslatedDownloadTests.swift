import AidokuRunner
import Foundation
import Testing
@testable import Aidoku

@Suite(.serialized)
@MainActor
struct TranslatedDownloadTests {
    @Test func backgroundSuspensionRetainsTranslatedQueueAndManualPause() async throws {
        let savedQueue = UserDefaults.standard.data(forKey: "Data.downloadQueueState")
        defer { UserDefaults.standard.set(savedQueue, forKey: "Data.downloadQueueState") }
        let queue = DownloadQueue(cache: DownloadCache())
        let manga = AidokuRunner.Manga(sourceKey: "background-resume-test", key: UUID().uuidString, title: "Test")
        let chapter = AidokuRunner.Chapter(key: "chapter", title: "Chapter")
        _ = await queue.add(chapters: [chapter], manga: manga, autoStart: false, translatesImages: true)
        await queue.applicationDidEnterBackground()
        #expect(await queue.suspendedForBackground)
        #expect(await queue.hasQueuedDownloads())
        await queue.pause()
        await queue.applicationDidBecomeActive()
        #expect(await !queue.suspendedForBackground)
        #expect(await !queue.isRunning())
        #expect(await queue.hasQueuedDownloads())
        let restored = try #require(await queue.queue[manga.sourceKey]?.first)
        #expect(restored.translatesImages == true)
        await queue.cancelDownloads(for: [restored.chapterIdentifier])
    }

    @Test func translationChoiceSurvivesQueuePersistenceAndOldQueuesStillDecode() throws {
        var item = Download.from(manga: AidokuRunner.Manga(sourceKey: "test", key: "manga", title: "Test"),
                                 chapter: AidokuRunner.Chapter(key: "chapter", title: "Chapter"))
        item.translatesImages = true
        let encoded = try JSONEncoder().encode(item)
        let restored = try JSONDecoder().decode(Download.self, from: encoded)
        #expect(restored.translatesImages == true)
        #expect(restored.chapterIdentifier == item.chapterIdentifier)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "translatesImages")
        let legacy = try JSONDecoder().decode(Download.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(legacy.translatesImages != true)
    }

    @Test func workAlreadyInTargetLanguageIsNotTranslated() throws {
        let suite = "work-language-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var settings = ReaderTranslationSettings(defaults: defaults)
        settings.targetLanguage = "ko"
        for language in ["ko", "ko-KR", "ko_KR", "KO"] { #expect(!settings.translatesWork(language: language), "\(language)") }
        for language in [nil, "", "ja", "en", "multi", "xx", "zh-Hans"] { #expect(settings.translatesWork(language: language), "\(language ?? "nil")") }
        settings.targetLanguage = "zh"
        for language in ["zh", "zh-Hans", "zh-CN"] { #expect(!settings.translatesWork(language: language), "\(language)") }
        // Another script of the same language is still converted.
        for language in ["zh-Hant", "zh-TW", "zh-HK"] { #expect(settings.translatesWork(language: language), "\(language)") }
        settings.targetLanguage = "zh-Hant"
        #expect(!settings.translatesWork(language: "zh-TW") && settings.translatesWork(language: "zh-Hans"))
        settings.targetLanguage = "en"
        #expect(!settings.translatesWork(language: "en-US") && settings.translatesWork(language: "ja"))
    }

    @Test func translatedDownloadUsesReaderGlossaryAndSkipsTargetLanguageWorks() throws {
        let suite = "download-glossary-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("ko", forKey: ReaderTranslationSettings.keyPrefix + "targetLanguage")
        let manga = AidokuRunner.Manga(sourceKey: "glossary-test", key: "manga", title: "Test", viewer: .leftToRight)
        let item = Download.from(manga: manga, chapter: AidokuRunner.Chapter(key: "chapter", language: "ja"))
        let settings = try #require(DownloadTask.translationSettings(for: item, sourceLanguage: "ko", defaults: defaults))
        // The same key the reader of this series uses, so both read and grow one glossary.
        #expect(settings.glossaryKey == TranslationGlossaryStore.key(item.mangaIdentifier))
        #expect(settings.glossaryKey == "glossary-test/manga")
        #expect(settings.readingDirection == .leftToRight)
        // The chapter language wins over the source's; without one the source's decides.
        let korean = Download.from(manga: manga, chapter: AidokuRunner.Chapter(key: "chapter", language: "ko-KR"))
        #expect(DownloadTask.translationSettings(for: korean, sourceLanguage: "ja", defaults: defaults) == nil)
        let unlabeled = Download.from(manga: manga, chapter: AidokuRunner.Chapter(key: "chapter"))
        #expect(DownloadTask.translationSettings(for: unlabeled, sourceLanguage: "ko", defaults: defaults) == nil)
        #expect(DownloadTask.translationSettings(for: unlabeled, sourceLanguage: nil, defaults: defaults) != nil)
    }

    @Test func concurrentGlossaryWritesFromReaderAndDownloadAllLand() async {
        let key = "glossary-concurrency-test/\(UUID())"
        let store = TranslationGlossaryStore.shared
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<40 {
                // Half shared (both write "Shared"), half each writer's own name.
                group.addTask {
                    await store.record([RemoteTranslationTerm(source: "Name\(i)", target: "Target\(i)"),
                                        RemoteTranslationTerm(source: "Shared", target: "Common")], into: key)
                }
            }
        }
        // The actor runs each read-modify-write whole: no page's votes are lost.
        let glossary = await store.glossary(key)
        #expect(glossary.pages == 40)
        #expect(glossary.entries.count == 41)
        #expect(glossary.entries["Shared"]?.votes["Common"] == 40)
    }
}
