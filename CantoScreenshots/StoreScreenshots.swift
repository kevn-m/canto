import XCTest

// Captures the App Store screenshot set. Run via scripts/store_screenshots.sh,
// never bare xcodebuild — the script resets the app (fresh onboarding +
// starter pack), pins the status bar, extracts the PNGs, and gates dimensions.
// Screenshots are XCTAttachments named NN-screen; the number is the store order.
final class StoreScreenshots: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func test_captureStoreScreenshots() throws {
        let app = XCUIApplication()
        app.launchArguments += ["--screenshot-seed"]
        app.launch()

        // Fresh install shows the onboarding cover; capture the welcome page
        // then swipe the tour (it's paged) to the starter-pack offer.
        let addPack = app.buttons["Add starter words"]
        XCTAssertTrue(
            app.staticTexts["JyutKeep"].waitForExistence(timeout: 15),
            "Onboarding welcome page never appeared — was the app reset before this run?"
        )
        snap("05-onboarding")
        var swipes = 0
        while !addPack.isHittable && swipes < 10 {
            app.swipeLeft()
            usleep(600_000)
            swipes += 1
        }
        XCTAssertTrue(addPack.isHittable, "Never reached the starter-pack page")
        addPack.tap()

        // Lookup with real results. Typed, not spoken — no mic permission.
        let field = app.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10), "Lookup text field missing")
        // "apple" over "eat": eat's top gloss is a polysemy pile-up
        // ("conquer/suffer/control/…") — ugly in a store shot.
        field.tap()
        field.typeText("apple\n")
        XCTAssertTrue(
            app.staticTexts["蘋果"].waitForExistence(timeout: 10),
            "Lookup for 'apple' produced no 蘋果 row"
        )
        sleep(2)
        snap("01-lookup")

        for (name, tab) in [("02-deck", "Deck"), ("03-climb", "Climb"), ("04-shop", "Shop")] {
            app.tabBars.buttons[tab].tap()
            sleep(2)
            snap(name)
        }
    }

    private func snap(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
