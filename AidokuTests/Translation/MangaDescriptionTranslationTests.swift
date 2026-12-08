import Testing
import Foundation
@testable import Aidoku

@Suite(.serialized) @MainActor
struct MangaDescriptionTranslationTests {
    @Test func cachedParagraphSurvivesAnotherParagraphFailingOffline() async {
        let fixture = TitleCacheFixture()
        var settings = isolatedSettings()
        settings.translateMangaDescriptions = true
        settings.targetLanguage = "ko"
        let cached = "A detective travels around the world."
        let missing = "Another story has never been translated."
        #expect(await MangaDescriptionTranslation.translate(cached, settings: settings,
            service: ReaderTranslationService(client: TitleTestClient(text: "번역된 설명")), diskCache: fixture.disk) == "번역된 설명")
        let offline = TitleTestClient(fail: true)
        let result = await MangaDescriptionTranslation.translate(missing + "\n\n" + cached, settings: settings,
            service: ReaderTranslationService(client: offline), diskCache: ReaderTranslationDiskCache(directory: fixture.root))
        #expect(result == missing + "\n\n번역된 설명")
        #expect(await offline.requests.count == 1)
    }

    @Test func failurePreservesFullDescriptionAndDoesNotCacheIt() async throws {
        let fixture = TitleCacheFixture()
        var settings = isolatedSettings()
        settings.translateMangaDescriptions = true
        let original = "A young detective travels around the world.\n\nHe discovers a secret hidden in an ancient city."
        #expect(await MangaDescriptionTranslation.translate(original, settings: settings,
            service: ReaderTranslationService(client: TitleTestClient(fail: true)), diskCache: fixture.disk) == original)
        #expect(try await fixture.disk.statistics().entries == 0)
    }

    @Test func longUnicodeDescriptionsAreNotTruncated() {
        let original = String(repeating: "長い物語の説明👨‍👩‍👧‍👦 and words\n", count: 2_000)
        let chunks = MangaDescriptionTranslation.chunks(original)
        #expect(chunks.count > 1)
        #expect(chunks.joined() == original)
        #expect(chunks.allSatisfy { $0.utf8.count <= RemoteTranslationRequest.maximumSegmentTextBytes })
    }
}
