import SwiftUI

@main
struct CantoApp: App {
    init() {
        #if DEBUG
        // Store screenshots only (scripts/store_screenshots.sh): a fresh
        // install's Shop shows $0 and no gear, which reads half-loaded.
        if ProcessInfo.processInfo.arguments.contains("--screenshot-seed") {
            let store = GameStore.shared
            if store.balance() == 0 {
                store.credit(125, reason: "screenshot_seed")
                for id in ["helm-knight", "chest-knight", "weap-knight-sword", "off-knight-shield"] {
                    _ = store.buyGear(id: id)
                }
                store.equip(slot: .helmet, id: "helm-knight")
                store.equip(slot: .chest, id: "chest-knight")
                store.equip(slot: .weapon, id: "weap-knight-sword")
                store.equip(slot: .offhand, id: "off-knight-shield")
            }
        }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            AppShellView()
        }
    }
}
