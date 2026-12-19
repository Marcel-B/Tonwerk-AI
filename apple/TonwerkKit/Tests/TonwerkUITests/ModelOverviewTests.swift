import Foundation
import TonwerkKit
import XCTest
@testable import TonwerkUI

final class ModelOverviewTests: XCTestCase {
    func testSongsWaitForTheGateOrForYuE2() throws {
        XCTAssertEqual(QueueWait.reason(worker: nil), "wartet auf die Schranke")
        XCTAssertEqual(QueueWait.reason(worker: try worker("stopped", busy: false)), "wartet auf die Schranke")
        XCTAssertEqual(QueueWait.reason(worker: try worker("starting", busy: false)), "startet gleich")
        XCTAssertEqual(QueueWait.reason(worker: try worker("ready", busy: true)), "bis YuE2 fertig ist")
    }

    func testTheFirstOfAnAreaWaitsAtTheGateTheOthersForTheOneBefore() {
        XCTAssertEqual(QueueWait.turn(0), "wartet auf die Schranke")
        XCTAssertEqual(QueueWait.turn(1), "nach dem Auftrag davor")
        XCTAssertEqual(QueueWait.turn(3), "nach dem Auftrag davor")
    }

    @MainActor
    func testTilesSayWhoComputesAndWhatWaits() throws {
        let model = AppModel(defaults: UserDefaults(suiteName: "ModelOverviewTests-\(UUID().uuidString)")!)
        XCTAssertEqual(model.shownModels, [.yue, .lyrics, .voice], "the occasional ones stay away without work")
        XCTAssertEqual(model.state(of: .yue), "frei")
        model.worker = try worker("ready", busy: false)
        XCTAssertEqual(model.state(of: .yue), "geladen")

        // The gate lets several work at once: YuE2's session and a picture light up together.
        model.worker = try worker("ready", busy: true)
        model.images["i1"] = try JSONDecoder.tonwerk().decode(Components.Schemas.ImageState.self, from: Data("""
            {"id":"i1","songId":"run/song1","modelId":"klein","modelLabel":"Klein","prompt":"p","seed":1,
             "stage":"painting","fraction":0.5,"createdAt":"2026-12-19T10:00:00Z","updatedAt":"2026-12-19T10:00:00Z",
             "finished":false}
            """.utf8))
        XCTAssertTrue(model.isWorking(.yue))
        XCTAssertTrue(model.isWorking(.image))
        XCTAssertFalse(model.isWorking(.lyrics))
        XCTAssertEqual(model.shownModels, [.yue, .lyrics, .voice, .image])
        XCTAssertEqual(model.state(of: .image), "rechnet")
        XCTAssertEqual(model.state(of: .yue), "rechnet")
    }

    private func worker(_ status: String, busy: Bool) throws -> Components.Schemas.WorkerInfo {
        try JSONDecoder.tonwerk().decode(
            Components.Schemas.WorkerInfo.self,
            from: Data(#"{"status":"\#(status)","busy":\#(busy),"studioRunning":false,"lastError":null}"#.utf8))
    }
}
