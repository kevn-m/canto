#if DEBUG
import Foundation

// Launch args for harness/sim, so an agent can drive the simulator without
// touching Google, Apple or the live Worker. Debug only.
//   -harnessProxy http://127.0.0.1:<port>/translate   send the Pick to harness/fake-proxy.mjs
//   -harnessPremium entitled|none                     skip StoreKit and pin the subscription state
//   -harnessQuickClimb YES                            every floor of a new climb has 1 HP
enum HarnessOverrides {
    static let fakeJWS = "harness-fake-jws"

    // Loopback only: a typo must never point a test run at a real server.
    static var proxyURL: URL? {
        guard let raw = UserDefaults.standard.string(forKey: "harnessProxy"),
              let url = URL(string: raw), url.host == "127.0.0.1" else { return nil }
        return url
    }

    static var quickClimb: Bool {
        UserDefaults.standard.bool(forKey: "harnessQuickClimb")
    }

    static var premium: String? {
        UserDefaults.standard.string(forKey: "harnessPremium")
    }
}
#endif
