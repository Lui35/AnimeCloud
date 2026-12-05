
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
        func elapsed() -> Int {
            let fields = (position.value as? String ?? "").split(separator: ":").compactMap { Int($0) }
            guard fields.count == 2 else { return -1 }
            return fields[0] * 60 + fields[1]
        }
        let jumped = NSPredicate { _, _ in (30...59).contains(elapsed()) }
        expectation(for: jumped, evaluatedWith: position)
        waitForExpectations(timeout: 12)
        XCTAssertFalse(intro.exists)
        app.buttons["Close player"].tap()
        app.buttons["Reopen episode 2"].tap()
        XCTAssertTrue(intro.waitForExistence(timeout: 10))
        XCTAssertEqual(intro.label, "Skip intro")
        intro.tap()
        expectation(for: jumped, evaluatedWith: position)
        waitForExpectations(timeout: 8)
    }

    @MainActor
    func testSecondEpisodeUsesItsOutroWhileRemainingFullscreen() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--intro-advance-fixture", "--intro-advance-fullscreen"]
        app.launch()
        let open = app.buttons["Open test episode"]
        XCTAssertTrue(open.waitForExistence(timeout: 15))
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: open)
        waitForExpectations(timeout: 10)
        open.tap()

        let next = app.buttons["Play Next"].firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 25), app.debugDescription)
        next.tap()
        let forward = app.buttons["Go forward 15 seconds"].firstMatch
        if !forward.waitForExistence(timeout: 6) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.23)).tap()
        }
        XCTAssertTrue(forward.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Episode 2"].exists, app.debugDescription)
        XCTAssertFalse(next.exists, "Play Next must wait for episode 2’s outro.")
        let position = app.sliders["Playback position"].firstMatch
        for step in 1...3 {
            forward.tap()
            let moved = NSPredicate { _, _ in
                let components = (position.value as? String ?? "").split(separator: ":")
                guard components.count == 2, let seconds = Int(components[1]) else { return false }
                return seconds >= step * 15 - 1
            }
            expectation(for: moved, evaluatedWith: position)
            waitForExpectations(timeout: 6)
        }
        XCTAssertTrue(next.waitForExistence(timeout: 3), "Missing Play Next during episode 2’s 0:40–0:58 outro in fullscreen.")
        XCTAssertTrue(app.buttons["Exit full screen"].exists)
    }
}
