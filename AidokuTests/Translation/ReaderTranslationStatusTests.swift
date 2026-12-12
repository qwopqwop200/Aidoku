import Foundation
import Testing
import UIKit
@testable import Aidoku

/// The reader's waiting pill, the stage relay behind it and "Flag this page".
struct ReaderTranslationStatusTests {
    @Test func pillAppearsOnlyAfterTheDelay() {
        var schedule = ReaderTranslationStatusSchedule()
        #expect(!schedule.isShown(at: 0) && schedule.appearsAt == nil)
        schedule.update(.recognizing, now: 10)
        #expect(!schedule.isShown(at: 10.49))
        #expect(schedule.isShown(at: 10.5) && schedule.appearsAt == 10.5)
        // A stage change while waiting keeps the clock.
        schedule.update(.translating, now: 10.3)
        #expect(schedule.appearsAt == 10.5 && schedule.stage == .translating)
        // Done: hidden at once; a new wait starts the delay again.
        schedule.update(nil, now: 11)
        #expect(!schedule.isShown(at: 11) && schedule.appearsAt == nil)
        schedule.update(.painting, now: 12)
        #expect(!schedule.isShown(at: 12.2) && schedule.isShown(at: 12.5))
    }

    @Test func pageThatFinishesBeforeTheDelayNeverShowsThePill() {
        var schedule = ReaderTranslationStatusSchedule()
        schedule.update(.recognizing, now: 0)
        schedule.update(nil, now: 0.3)
        #expect(!schedule.isShown(at: 0.6) && schedule.appearsAt == nil)
    }

    @Test func lateObserverHearsTheLatestStage() {
        let relay = PipelineStageRelay(), heard = PipelineSentIDs(), late = PipelineSentIDs()
        let first = UUID()
        relay.observe(first) { heard.append([$0.rawValue]) }
        relay.send(.recognizing)
        relay.send(.translating)
        relay.observe(UUID()) { late.append([$0.rawValue]) }
        #expect(late.ids == [1])
        relay.remove(first)
        relay.send(.painting)
        #expect(heard.ids == [0, 1] && late.ids == [1, 2])
        #expect(PipelinePageStage.recognizing < .translating && .translating < .painting)
    }

    @Test func retranslationForgetsTheFinishedProviderRequest() async throws {
        let requests = PipelinePaidRequests()
        let request = PipelinePaidRequests.Request(blocks: [], pageSize: CGSize(width: 1, height: 1), image: nil)
        let send: (UUID, TranslationRequestPriority) -> Task<[PipelineBlock], Error> = { _, _ in Task { () throws -> [PipelineBlock] in [] } }
        #expect(!requests.request(for: "k", request, priority: .foreground, send: send).joined)
        #expect(requests.request(for: "k", request, priority: .foreground, send: send).joined)
        requests.remove("k")
        #expect(!requests.request(for: "k", request, priority: .foreground, send: send).joined)
    }

    @MainActor @Test func flagSavesImagesAndReport() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FlaggedPages-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 6)).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 6))
        }
        let report = ReaderTranslationPageFlag.Report(
            flaggedAt: "2026-12-12T00:00:00Z", appVersion: "1", sourceId: "s", chapterId: "c", page: 3, pageKey: "p",
            cacheKey: "k", imageWidth: 4, imageHeight: 6, provider: "openai", model: "m", sourceLanguage: "auto",
            targetLanguage: "ko", pipelineVersion: "v", renderVersion: "r",
            regions: [.init(band: 0, id: 1, source: "本当に", translation: "정말", role: .dialogue)])
        let folder = try ReaderTranslationPageFlag.save(source: image, translated: image, report: report, under: root,
                                                        at: Date(timeIntervalSince1970: 0))
        #expect(folder.lastPathComponent.hasSuffix("-p3"))
        for name in ["source.png", "translated.jpg", "report.json"] {
            #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path))
        }
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("report.json"))) as? [String: Any]
        #expect(json?["model"] as? String == "m" && json?["page"] as? Int == 3)
        let regions = json?["regions"] as? [[String: Any]]
        #expect(regions?.first?["translation"] as? String == "정말" && regions?.first?["role"] as? String == "dialogue")
        // Without a translated image only the source and report are written.
        let second = try ReaderTranslationPageFlag.save(source: image, translated: nil, report: report,
                                                        under: root.appendingPathComponent("b"), at: Date())
        #expect(!FileManager.default.fileExists(atPath: second.appendingPathComponent("translated.jpg").path))
    }
}
