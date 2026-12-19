import Foundation
import XCTest
@testable import iReloc

final class AppChromeStateTests: XCTestCase {
    @MainActor
    func testBoundOrPopulatedStateCannotBecomeAnotherModelsChrome() async throws {
        let state = AppChromeState(appLanguage: .ja, appearanceMode: .dark)
        let first = AppChromeState.bind(state, language: .ja, appearance: .dark)
        let second = AppChromeState.bind(state, language: .en, appearance: .light)
        XCTAssertTrue(first === state)
        XCTAssertFalse(second === state)
        XCTAssertEqual(second.appLanguage, .en)
        XCTAssertEqual(state.appLanguage, .ja)
        let stale = AppChromeState(appLanguage: .en, appearanceMode: .system)
        stale.alertMessage = "Previous alert"
        XCTAssertFalse(AppChromeState.bind(stale, language: .en, appearance: .system) === stale)
        XCTAssertEqual(stale.alertMessage, "Previous alert")
    }

    @MainActor
    func testDismissalCannotAdvanceTwoPromptsOrConsumeARepeatedURL() async throws {
        let state = AppChromeState(appLanguage: .en, appearanceMode: .system)
        let a = PendingExternalAction.command(.stop(refresh: false), summary: "A")
        let b = PendingExternalAction.command(.refresh, summary: "B")
        state.enqueue(a)
        let oldID = state.promptID
        state.enqueue(a)
        state.enqueue(b)
        state.enqueue(b)
        XCTAssertEqual(state.takeAction(for: oldID), a)
        XCTAssertNil(state.takeAction(for: oldID))

        let drained = XCTestExpectation(description: "Next prompt presented")
        DispatchQueue.main.async { drained.fulfill() }
        let result = await XCTWaiter.fulfillment(of: [drained], timeout: 2)
        XCTAssertEqual(result, .completed)
        XCTAssertNil(state.takeAction(for: oldID))
        XCTAssertEqual(state.takeAction(for: state.promptID), b)
        state.enqueue(a)
        XCTAssertNil(state.takeAction(for: oldID))
        XCTAssertEqual(state.pendingExternalAction, a)
    }
}
