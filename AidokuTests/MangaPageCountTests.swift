import AidokuRunner
import Testing
@testable import Aidoku

@Suite struct MangaPageCountTests {
    @Test func parsesHitomiDescription() {
        let description = """
        Japanese title: テスト
        Type: doujinshi  
        Pages: 42  
        Series: original
        """
        #expect(AidokuRunner.Manga.parsePageCount(from: description) == 42)
    }

    @Test func parsesEhentaiAndNhentaiDescriptions() {
        #expect(AidokuRunner.Manga.parsePageCount(from: "Language: korean\nPages: 128") == 128)
        #expect(AidokuRunner.Manga.parsePageCount(from: "pages: 19 pages") == 19)
    }

    @Test func returnsNilWhenMissingOrNonPositive() {
        #expect(AidokuRunner.Manga.parsePageCount(from: nil) == nil)
        #expect(AidokuRunner.Manga.parsePageCount(from: "") == nil)
        #expect(AidokuRunner.Manga.parsePageCount(from: "Type: manga\nPages: 0") == nil)
        #expect(AidokuRunner.Manga.parsePageCount(from: "No page info here") == nil)
    }
}
