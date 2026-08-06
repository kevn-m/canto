import StoreKitTest
import XCTest
@testable import Canto

// Headless-safe StoreKit coverage only. SKTestSession's session controls
// fail under xcodebuild's test host (SKInternalErrorDomain 3) and purchase()
// hangs on a missing UI anchor, so purchase/expiry/restore scenarios are an
// Xcode-run/device gate (tech-plan "StoreKit verification"), not unit tests.
// The session here exists to point StoreKit at Canto.storekit so product
// loading and the fresh-install state are real.
@MainActor
final class PremiumStoreTests: XCTestCase {
    private var session: SKTestSession!

    override func setUp() async throws {
        try await super.setUp()
        session = try SKTestSession(configurationFileNamed: "Canto")
    }

    override func tearDown() async throws {
        session = nil
        try await super.tearDown()
    }

    func test_freshInstall_isNotSubscribedAndTrialEligible_withRealOffer() async {
        let store = PremiumStore()
        await store.prepare()

        XCTAssertEqual(store.accessState, .notSubscribed(trialEligible: true))
        XCTAssertNil(store.transactionJWS, "JWS must be nil outside .entitled")
        // Display data comes from StoreKit, never hardcoded — assert it made
        // the round trip from the configuration file.
        XCTAssertEqual(store.offer?.displayName, "JyutKeep Plus")
        XCTAssertEqual(store.offer?.trialText, "1 week free")
        XCTAssertFalse(store.offer?.displayPrice.isEmpty ?? true)
    }

    func test_markNeedsAttention_clearsJWSAndSetsState() async {
        let store = PremiumStore()
        await store.prepare()

        store.markNeedsAttention()

        XCTAssertEqual(store.accessState, .needsAttention)
        XCTAssertNil(store.transactionJWS)
    }
}
