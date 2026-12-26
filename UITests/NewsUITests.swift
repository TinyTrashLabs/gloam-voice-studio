import XCTest

final class NewsUITests: XCTestCase {
    @MainActor
    func testBrowseStoryMakeAndReplay() {
        let app = XCUIApplication()
        app.launchArguments = ["--news-story", "moon"]
        app.launch()
        let make = app.buttons["news-make-story"]
        XCTAssertTrue(make.waitForExistence(timeout: 8))
        make.click()
        let replay = app.buttons["news-making-play"].firstMatch
        XCTAssertTrue(replay.waitForExistence(timeout: 12))
        replay.click()
        let open = app.buttons["news-open-player"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        app.typeKey("1", modifierFlags: .command)
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.click()
        XCTAssertTrue(app.sliders["news-player-seek"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testFailedSourceAndVoiceConflict() {
        let app = XCUIApplication()
        app.launchArguments = ["--news-fixture", "failed"]
        app.launch()
        XCTAssertTrue(app.buttons["news-retry-noirlab"].waitForExistence(timeout: 8))
        app.terminate()
        app.launchArguments = ["--news-fixture", "voiceConflict"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["news-voice-conflict"].firstMatch.waitForExistence(timeout: 8))
    }
}
