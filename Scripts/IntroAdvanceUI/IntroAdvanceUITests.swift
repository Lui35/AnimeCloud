
import XCTest

final class IntroAdvanceUITests: XCTestCase {
    @MainActor
    func testSkipIntroAppearsAfterTappingPlayNextOnColdPCStream() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--intro-advance-fixture"]
        app.launch()
        let open = app.buttons["Open test episode"]
        XCTAssertTrue(open.waitForExistence(timeout: 15))
        let enabled = NSPredicate(format: "enabled == true")
        expectation(for: enabled, evaluatedWith: open)
        waitForExpectations(timeout: 10)
        open.tap()
        let next = app.buttons["Play Next"].firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 25), app.debugDescription)
        next.tap()
        XCTAssertTrue(app.navigationBars["Episode 2"].waitForExistence(timeout: 10))
        let homePC = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Home PC · A+A HQ")).firstMatch
        XCTAssertTrue(homePC.waitForExistence(timeout: 12))
        let intro = app.buttons.matching(identifier: "intro-skip").firstMatch
        let position = app.sliders["Playback position"]
        XCTAssertTrue(intro.waitForExistence(timeout: 5), "Skip intro is missing at the opening of cold PC episode 2")
        XCTAssertEqual(intro.label, "Skip intro")
        intro.tap()
        XCTAssertEqual(intro.label, "Preparing intro skip", app.debugDescription)
        XCTAssertFalse(intro.isEnabled)
        func elapsed() -> Int {
            let fields = (position.value as? String ?? "").split(separator: ":").compactMap { Int($0) }
            guard fields.count == 2 else { return -1 }
            return fields[0] * 60 + fields[1]
        }
        XCTAssertTrue((0..<12).contains(elapsed()), "The video should still be in the opening")
        let jumped = NSPredicate { _, _ in (30...59).contains(elapsed()) }
        expectation(for: jumped, evaluatedWith: position)
        waitForExpectations(timeout: 20)
        XCTAssertFalse(intro.exists)
        app.buttons["Close player"].tap()
        app.buttons["Reopen episode 2"].tap()
        XCTAssertTrue(intro.waitForExistence(timeout: 10))
        XCTAssertEqual(intro.label, "Skip intro")
        intro.tap()
        expectation(for: jumped, evaluatedWith: position)
        waitForExpectations(timeout: 8)
    }
}
