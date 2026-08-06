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
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--screenshot-strike") {
                Self.strikePreview
            } else {
                AppShellView()
            }
            #else
            AppShellView()
            #endif
        }
    }

    #if DEBUG
    // Store screenshots only: the Mastered flame strike pinned mid-frame,
    // same fixture as DesignSnapshotTests' battle-flame-strike. previewHand
    // skips the deal and nothing clears the pinned FX until a card is played,
    // so the frame holds for the capture.
    private static var strikePreview: some View {
        var state = TowerEngine.makeFreshRun()
        state.enemyHP = 5
        state.partyHP = 4
        return BattleView(
            runState: .constant(state),
            onVictory: {}, onDefeat: {}, onAbandon: {},
            previewHand: [
                CardRecord(id: 1, traditional: "獅子", jyutping: "si1 zi2", english: "lion", box: 3, dueOn: "2026-01-01"),
                CardRecord(id: 2, traditional: "大象", jyutping: "daai6 zoeng6", english: "elephant", box: 2, dueOn: "2026-01-01"),
                CardRecord(id: 3, traditional: "食", jyutping: "sik6", english: "eat", box: 0, dueOn: "2026-01-01"),
            ],
            previewAttackFX: 3
        )
    }
    #endif
}
