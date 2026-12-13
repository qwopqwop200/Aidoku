import Foundation
import Testing
import UIKit
@testable import Aidoku

/// The reader's waiting pill, the stage relay behind it and "Flag this page".
struct ReaderTranslationStatusTests {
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
