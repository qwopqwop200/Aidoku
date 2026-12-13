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
        #expect(!schedule.isShown(at: 10.99))
        #expect(schedule.isShown(at: 11) && schedule.appearsAt == 11)
        // A stage change while waiting keeps the clock.
        schedule.update(.translating, now: 10.3)
        #expect(schedule.appearsAt == 11 && schedule.stage == .translating)
        // Done long after it appeared: hidden at once; a new wait starts the delay again.
        schedule.update(nil, now: 12)
        #expect(!schedule.isShown(at: 12) && schedule.appearsAt == nil && schedule.hidesAt == nil)
        schedule.update(.painting, now: 13)
        #expect(!schedule.isShown(at: 13.9) && schedule.isShown(at: 14))
    }

    @Test func pageThatFinishesBeforeTheDelayNeverShowsThePill() {
        var schedule = ReaderTranslationStatusSchedule()
        schedule.update(.recognizing, now: 0)
        schedule.update(nil, now: 0.9)
        #expect(!schedule.isShown(at: 0.9) && !schedule.isShown(at: 1.2) && schedule.appearsAt == nil)
    }

    @Test func shownPillStaysAtLeastTheMinimum() {
        var schedule = ReaderTranslationStatusSchedule()
        schedule.update(.recognizing, now: 0)
        // Appeared at 1.0, done at 1.1: still shown until 1.4.
        schedule.update(nil, now: 1.1)
        #expect(schedule.isShown(at: 1.1) && schedule.isShown(at: 1.39) && !schedule.isShown(at: 1.4))
        #expect(schedule.hidesAt == 1.4)
        // A new wait while it lingers keeps it up.
        schedule.update(.translating, now: 1.2)
        #expect(schedule.isShown(at: 1.2) && schedule.hidesAt == nil)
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
}
