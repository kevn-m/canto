import Foundation
import GRDB

// A card plus its box/due state, for DeckView.
struct DeckEntry: Identifiable, Hashable {
    let id: Int64
    let traditional: String
    let jyutping: String
    let english: String
    let photoFilename: String?
    let benched: Bool
    let box: Int
    let dueOn: String
}

struct ShopItem: Identifiable, Hashable {
    let id: Int64
    let name: String
    let price: Int
    let archived: Bool
}

private enum GameStoreError: Error, LocalizedError {
    case stateEncodingFailed
    case unknownCard(Int64)
    case itemUnavailable(String)
    case invalidPrice(Int)
    case unknownGear(String)
    case gearNotOwned(String)
    case unknownAvatar(String)
    case reviewWithoutCard(String)

    var errorDescription: String? {
        switch self {
        case .stateEncodingFailed: return "Couldn't encode the run state."
        case .unknownCard(let id): return "No card state found for card \(id)."
        case .itemUnavailable(let name): return "\(name) is no longer in the shop."
        case .invalidPrice(let price): return "A shop price must be positive, not \(price)."
        case .unknownGear(let id): return "\(id) isn't a real piece of gear."
        case .gearNotOwned(let id): return "Can't equip \(id) - it hasn't been bought yet."
        case .unknownAvatar(let id): return "\(id) isn't a real avatar."
        case .reviewWithoutCard(let traditional): return "The snapshot has a review for \(traditional) but no matching card."
        }
    }
}

/// Writes game.sqlite in Application Support: the deck, box state, reviews,
/// bux ledger, shop, and Run snapshots. Third database, third failure
/// contract: unlike LogStore (swallows) and DictionaryStore (fatalErrors),
/// a broken wallet must be visible, not silent - open and write failures
/// set `lastError` and nothing ever crashes. `lastError` is sticky until
/// `clearError()` - the UI dismisses it, success doesn't.
final class GameStore: ObservableObject {
    static let shared = GameStore()

    @Published private(set) var lastError: String?

    private let dbQueue: DatabaseQueue?
    private let photos: CardPhotos

    init(directory: URL = GameStore.defaultDirectory) {
        photos = CardPhotos(directory: directory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let path = directory.appendingPathComponent("game.sqlite").path
            let queue = try DatabaseQueue(path: path)
            try queue.write { db in try Self.createSchema(db) }
            dbQueue = queue
        } catch {
            dbQueue = nil
            NSLog("GameStore: open failed: %@", String(describing: error))
            reportError(Self.openFailedMessage)
        }
    }

    private static func createSchema(_ db: Database) throws {
        let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS cards (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              traditional TEXT NOT NULL,
              jyutping TEXT NOT NULL,
              english TEXT NOT NULL,
              photo_filename TEXT,
              benched INTEGER NOT NULL DEFAULT 0,
              created_at TEXT NOT NULL,
              UNIQUE(traditional, jyutping)
            )
            """)
        // 'dad' stays legal in the CHECK to avoid a PK rebuild on the live
        // wallet DB; app code only ever writes 'kid' now (see the migration below).
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS card_states (
              card_id INTEGER NOT NULL REFERENCES cards(id),
              player TEXT NOT NULL CHECK (player IN ('dad','kid')),
              box INTEGER NOT NULL DEFAULT 0 CHECK (box BETWEEN 0 AND 3),
              due_on TEXT NOT NULL DEFAULT '1970-01-01',
              PRIMARY KEY (card_id, player)
            )
            """)
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS reviews (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              card_id INTEGER NOT NULL,
              player TEXT NOT NULL,
              result TEXT NOT NULL CHECK (result IN ('hit','whiff')),
              reviewed_at TEXT NOT NULL
            )
            """)
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS bux_ledger (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              amount INTEGER NOT NULL,
              reason TEXT NOT NULL,
              created_at TEXT NOT NULL
            )
            """)
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS shop_items (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              name TEXT NOT NULL,
              price INTEGER NOT NULL,
              archived INTEGER NOT NULL DEFAULT 0
            )
            """)
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS runs (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              run_date TEXT NOT NULL,
              state_json TEXT NOT NULL,
              finished INTEGER NOT NULL DEFAULT 0
            )
            """)
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS meta (
              key TEXT PRIMARY KEY,
              value TEXT NOT NULL
            )
            """)
        // v1 had run_date UNIQUE (one Run per day). Kevin dropped that rule,
        // and a populated device db still carries the constraint in its
        // table definition - rebuild the table to shed it.
        if version == 1 {
            try db.execute(sql: """
                ALTER TABLE runs RENAME TO runs_v1;
                CREATE TABLE runs (
                  id INTEGER PRIMARY KEY AUTOINCREMENT,
                  run_date TEXT NOT NULL,
                  state_json TEXT NOT NULL,
                  finished INTEGER NOT NULL DEFAULT 0
                );
                INSERT INTO runs (id, run_date, state_json, finished)
                  SELECT id, run_date, state_json, finished FROM runs_v1;
                DROP TABLE runs_v1
                """)
        }
        // Single-player: the dad/kid hot seat is gone. Keep the player column
        // (rebuilding the PK on the live wallet DB isn't worth it), collapse to
        // the kid's rows, and reset every box - Kevin chose a fresh start over
        // carrying old progress forward. Fires for v1 and v2 both: a device
        // that skipped the v2 release jumps 1 -> 3 and must still reset.
        if version == 1 || version == 2 {
            try db.execute(sql: "DELETE FROM card_states WHERE player = 'dad'")
            try db.execute(sql: "UPDATE card_states SET box = 0, due_on = '1970-01-01'")
        }
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS badges (
              badge_id TEXT PRIMARY KEY,
              earned_at TEXT NOT NULL
            )
            """)
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS gear (
              gear_id TEXT PRIMARY KEY,
              acquired_at TEXT NOT NULL
            )
            """)
        // v5: hats are helmet-slot gear now. Same ids - the wallet paid for
        // them - so only the meta key moves. UPDATE OR REPLACE (not UPDATE):
        // meta.key is the primary key, and a plain UPDATE would throw if both
        // keys somehow existed. On a fresh db this matches zero rows.
        if version < 5 {
            try db.execute(sql: "UPDATE OR REPLACE meta SET key = 'equipped_helmet' WHERE key = 'equipped_hat'")
        }
        // Schema version stamp so a future release can migrate a
        // populated device db instead of no-op'ing on IF NOT EXISTS.
        try db.execute(sql: "PRAGMA user_version = 5")
    }

    // The banner is read by a kid, so it says what happened in plain words.
    // The SQLite detail goes to the log instead.
    static let openFailedMessage = "Your game couldn't load. Close JyutKeep and open it again."
    static let readFailedMessage = "Your game couldn't load just now. Try again."
    static let saveFailedMessage = "That didn't save. Try again."

    func clearError() {
        reportError(nil)
    }

    // GRDB runs read/write closures on its own serial queue, so any error
    // found mid-query must hop to main before touching the @Published var.
    private func reportError(_ message: String?) {
        if Thread.isMainThread {
            lastError = message
        } else {
            DispatchQueue.main.async { self.lastError = message }
        }
    }

    private static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    // MARK: - Read/write helpers
    //
    // GameStore's failure contract (never crash, never swallow) applies to
    // every method below, so these three collapse the guard-dbQueue/do/catch
    // boilerplate LogStore repeats per method into one place.

    private func readValue<T>(default defaultValue: T, _ block: (Database) throws -> T) -> T {
        guard let dbQueue else {
            reportError(Self.openFailedMessage)
            return defaultValue
        }
        do {
            return try dbQueue.read(block)
        } catch {
            NSLog("GameStore: read failed: %@", String(describing: error))
            reportError(Self.readFailedMessage)
            return defaultValue
        }
    }

    private func writeValue<T>(default defaultValue: T, _ block: (Database) throws -> T) -> T {
        guard let dbQueue else {
            reportError(Self.openFailedMessage)
            return defaultValue
        }
        do {
            return try dbQueue.write(block)
        } catch {
            NSLog("GameStore: write failed: %@", String(describing: error))
            reportError(Self.saveFailedMessage)
            return defaultValue
        }
    }

    private func write(_ block: (Database) throws -> Void) {
        writeValue(default: ()) { db in try block(db) }
    }

    private func encodeStateJSON(_ state: RunState) throws -> String {
        let data = try JSONEncoder().encode(state)
        guard let json = String(data: data, encoding: .utf8) else {
            throw GameStoreError.stateEncodingFailed
        }
        return json
    }

    // A box outside 0...3 means corrupt data slipped past the CHECK
    // constraint (or predates it); the row is skipped and surfaced rather
    // than handed to ReviewEngine, which doesn't expect it.
    private func validBox(_ box: Int, cardId: Int64) -> Bool {
        guard (0...3).contains(box) else {
            reportError("Corrupt card state: box \(box) out of range for card \(cardId).")
            return false
        }
        return true
    }

    // Shared row -> CardRecord hydration for dueCards/nextCards.
    private func hydrateCardRecords(_ rows: [Row], excluding: Set<Int64>) -> [CardRecord] {
        rows.compactMap { row -> CardRecord? in
            let id: Int64 = row["id"]
            guard !excluding.contains(id) else { return nil }
            let box: Int = row["box"]
            guard validBox(box, cardId: id) else { return nil }
            return CardRecord(
                id: id, traditional: row["traditional"], jyutping: row["jyutping"],
                english: row["english"], box: box, dueOn: row["due_on"], photoFilename: row["photo_filename"]
            )
        }
    }

    // MARK: - Deck

    // Checkpoint read and import are separate transactions; two overlapping
    // calls stay harmless only because INSERT OR IGNORE and the forward-only
    // checkpoint are idempotent. Keep them that way.
    func syncDeck(from log: LogStore) {
        let lastId = readValue(default: Int64(0)) { db in
            try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: ["last_imported_lookup_id"])
                .flatMap { Int64($0) } ?? 0
        }

        let lookups = log.lookupsWithChosenSense(afterId: lastId)
        guard !lookups.isEmpty else { return }

        let createdAt = ISO8601DateFormatter().string(from: Date())
        write { db in
            for lookup in lookups {
                guard let traditional = lookup.chosenTraditional, let jyutping = lookup.chosenJyutping else { continue }
                try db.execute(
                    sql: "INSERT OR IGNORE INTO cards (traditional, jyutping, english, created_at) VALUES (?, ?, ?, ?)",
                    arguments: [
                        traditional, jyutping,
                        lookup.heardText.lowercased().trimmingCharacters(in: .whitespacesAndNewlines),
                        createdAt,
                    ]
                )
                guard db.changesCount > 0 else { continue }
                let cardId = db.lastInsertedRowID
                try db.execute(
                    sql: "INSERT INTO card_states (card_id, player) VALUES (?, 'kid')",
                    arguments: [cardId]
                )
            }
            let maxId = lookups.map(\.id).max() ?? lastId
            try db.execute(
                sql: "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)",
                arguments: ["last_imported_lookup_id", String(maxId)]
            )
        }
    }

    // Deals the starter pack straight into the Deck — not as fake lookups;
    // History stays a log of real lookups (ADR 0023). INSERT OR IGNORE +
    // UNIQUE(traditional, jyutping) makes it idempotent and dedupes against
    // words the player later Keeps.
    func addStarterCards(_ words: [StarterPack.Word]) {
        let createdAt = ISO8601DateFormatter().string(from: Date())
        write { db in
            for word in words {
                try db.execute(
                    sql: "INSERT OR IGNORE INTO cards (traditional, jyutping, english, created_at) VALUES (?, ?, ?, ?)",
                    arguments: [
                        word.traditional, word.jyutping,
                        word.english.lowercased().trimmingCharacters(in: .whitespacesAndNewlines),
                        createdAt,
                    ]
                )
                guard db.changesCount > 0 else { continue }
                try db.execute(
                    sql: "INSERT INTO card_states (card_id, player) VALUES (?, 'kid')",
                    arguments: [db.lastInsertedRowID]
                )
            }
        }
    }

    func deck() -> [DeckEntry] {
        readValue(default: []) { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.id, c.traditional, c.jyutping, c.english, c.photo_filename, c.benched,
                       cs.box, cs.due_on
                FROM cards c
                JOIN card_states cs ON cs.card_id = c.id AND cs.player = 'kid'
                ORDER BY c.id
                """)
            return rows.compactMap { row -> DeckEntry? in
                let id: Int64 = row["id"]
                let box: Int = row["box"]
                guard self.validBox(box, cardId: id) else { return nil }
                return DeckEntry(
                    id: id, traditional: row["traditional"], jyutping: row["jyutping"],
                    english: row["english"], photoFilename: row["photo_filename"], benched: row["benched"],
                    box: box, dueOn: row["due_on"]
                )
            }
        }
    }

    func setBenched(cardId: Int64, _ benched: Bool) {
        write { db in
            try db.execute(sql: "UPDATE cards SET benched = ? WHERE id = ?", arguments: [benched, cardId])
        }
    }

    func setBenched(cardIds: [Int64], _ benched: Bool) {
        guard !cardIds.isEmpty else { return }
        write { db in
            let marks = Array(repeating: "?", count: cardIds.count).joined(separator: ",")
            var arguments: [DatabaseValueConvertible] = [benched]
            arguments.append(contentsOf: cardIds)
            try db.execute(
                sql: "UPDATE cards SET benched = ? WHERE id IN (\(marks))",
                arguments: StatementArguments(arguments)
            )
        }
    }

    // Each preset rewrites EVERY card's bench flag, so applying one always
    // lands the same layout regardless of what came before - .wholeDeck is
    // the undo for the other two and for any manual benching.
    enum BenchPreset {
        case drillWeaker   // bench Mastered (box 3), unbench the rest
        case drillMastered // bench everything below Mastered
        case wholeDeck     // unbench every card
    }

    func applyBenchPreset(_ preset: BenchPreset) {
        let masteredSQL = """
            EXISTS (
                SELECT 1 FROM card_states cs
                WHERE cs.card_id = cards.id AND cs.player = 'kid' AND cs.box = 3
            )
            """
        write { db in
            switch preset {
            case .drillWeaker:
                try db.execute(sql: "UPDATE cards SET benched = \(masteredSQL)")
            case .drillMastered:
                try db.execute(sql: "UPDATE cards SET benched = NOT \(masteredSQL)")
            case .wholeDeck:
                try db.execute(sql: "UPDATE cards SET benched = 0")
            }
        }
    }

    func setPhoto(cardId: Int64, filename: String?) {
        write { db in
            try db.execute(sql: "UPDATE cards SET photo_filename = ? WHERE id = ?", arguments: [filename, cardId])
        }
    }

    func deckSize() -> Int {
        readValue(default: 0) { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM cards WHERE benched = 0") ?? 0
        }
    }

    // Split like fetchBalance/balance: finishRun awards streak badges from
    // inside its own open transaction, and re-entering dbQueue there deadlocks.
    private func fetchFinishedRunDates(_ db: Database) throws -> Set<String> {
        Set(try String.fetchAll(db, sql: "SELECT DISTINCT run_date FROM runs WHERE finished = 1"))
    }

    func finishedRunDates() -> Set<String> {
        readValue(default: []) { db in try self.fetchFinishedRunDates(db) }
    }

    // Database-scoped: called from inside finishRun's open transaction, so
    // it must never go through readValue/dbQueue.read (GRDB isn't reentrant).
    private func badgeStats(_ db: Database, finishing state: RunState) throws -> BadgeStats {
        let finishedRuns = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM runs WHERE finished = 1") ?? 0
        let victories = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM bux_ledger WHERE reason = 'boss_bonus'") ?? 0
        let lifetimeHits = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM reviews WHERE result = 'hit'") ?? 0
        let masteredCount = try Int.fetchOne(
            db, sql: "SELECT COUNT(*) FROM card_states WHERE box = 3 AND player = 'kid'") ?? 0
        let deckSize = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM cards WHERE benched = 0") ?? 0
        let streak = StreakEngine.length(dates: try self.fetchFinishedRunDates(db), today: ReviewEngine.todayString())

        let amounts = try Int.fetchAll(db, sql: "SELECT amount FROM bux_ledger ORDER BY id")
        var running = 0, walletEverReached = 0
        for amount in amounts {
            running += amount
            walletEverReached = max(walletEverReached, running)
        }

        // Forward-only (see BadgeEngine doc comment): only THIS finishing
        // run's boss counts, never historical state_json.
        let bossBeaten: String?
        if state.partyHP > 0, let bossFloor = state.floors.first(where: { $0.kind == .boss }) {
            switch Biome.containing(enemyName: bossFloor.enemyName) {
            case .tower: bossBeaten = "tower"
            case .forest: bossBeaten = "forest"
            case .desert: bossBeaten = "desert"
            }
        } else {
            bossBeaten = nil
        }

        return BadgeStats(
            finishedRuns: finishedRuns, victories: victories, bossBeaten: bossBeaten,
            lifetimeHits: lifetimeHits, masteredCount: masteredCount, deckSize: deckSize,
            streak: streak, walletEverReached: walletEverReached
        )
    }

    private func earnedBadgeIds(_ db: Database) throws -> Set<String> {
        Set(try String.fetchAll(db, sql: "SELECT badge_id FROM badges"))
    }

    // Read-only, called from BadgesView - never from inside finishRun's open
    // transaction (see earnedBadgeIds for that path).
    func earnedBadges() -> [(id: String, earnedAt: String)] {
        readValue(default: []) { db in
            let rows = try Row.fetchAll(db, sql: "SELECT badge_id, earned_at FROM badges ORDER BY earned_at")
            return rows.map { (id: $0["badge_id"], earnedAt: $0["earned_at"]) }
        }
    }

    // Refuses only while TODAY's Run is unfinished — a Run abandoned on a past
    // day is unresumable, so it must not block deletion forever. Guard, photo
    // read and cascade share one transaction, so a refused or failed write
    // returns nil and the photo file is deleted only when the rows really were.
    func deleteCard(cardId: Int64) {
        let filename = writeValue(default: String?.none) { db -> String? in
            let today = ReviewEngine.todayString()
            let unfinished = try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM runs WHERE run_date = ? AND finished = 0",
                arguments: [today]
            ) ?? 0
            guard unfinished == 0 else {
                self.reportError("Finish or abandon today's Run before deleting cards.")
                return nil
            }
            let filename = try String.fetchOne(db, sql: "SELECT photo_filename FROM cards WHERE id = ?", arguments: [cardId])
            try db.execute(sql: "DELETE FROM reviews WHERE card_id = ?", arguments: [cardId])
            try db.execute(sql: "DELETE FROM card_states WHERE card_id = ?", arguments: [cardId])
            try db.execute(sql: "DELETE FROM cards WHERE id = ?", arguments: [cardId])
            return filename
        }
        if let filename, !photos.delete(filename: filename) {
            NSLog("deleteCard: photo file delete failed for card %lld", cardId)
        }
    }

    // MARK: - Snapshot (ADR 0020)

    // The game.sqlite half of a snapshot. Reviews carry (traditional,
    // jyutping), not card ids — ids are AUTOINCREMENT and die in the import
    // remap. The checkpoint meta key stays home for the same reason.
    func snapshotRows() -> GameSnapshot.GameRows {
        readValue(default: GameSnapshot.GameRows(
            cards: [], ledger: [], reviews: [], runs: [], shopItems: [], badges: [], gear: [], meta: [:]
        )) { db in
            let cards = try Row.fetchAll(db, sql: """
                SELECT c.traditional, c.jyutping, c.english, c.benched, c.created_at, cs.box, cs.due_on
                FROM cards c
                JOIN card_states cs ON cs.card_id = c.id AND cs.player = 'kid'
                ORDER BY c.id
                """).map { row in
                GameSnapshot.Card(
                    traditional: row["traditional"], jyutping: row["jyutping"], english: row["english"],
                    benched: row["benched"], createdAt: row["created_at"], box: row["box"], dueOn: row["due_on"]
                )
            }
            let ledger = try Row.fetchAll(db, sql: "SELECT amount, reason, created_at FROM bux_ledger ORDER BY id").map {
                GameSnapshot.LedgerEntry(amount: $0["amount"], reason: $0["reason"], createdAt: $0["created_at"])
            }
            let reviews = try Row.fetchAll(db, sql: """
                SELECT c.traditional, c.jyutping, r.result, r.reviewed_at
                FROM reviews r JOIN cards c ON c.id = r.card_id
                ORDER BY r.id
                """).map { row in
                GameSnapshot.Review(
                    traditional: row["traditional"], jyutping: row["jyutping"],
                    result: row["result"], reviewedAt: row["reviewed_at"]
                )
            }
            let runs = try Row.fetchAll(db, sql: "SELECT run_date, state_json, finished FROM runs WHERE finished = 1 ORDER BY id").map {
                GameSnapshot.Run(runDate: $0["run_date"], stateJson: $0["state_json"], finished: $0["finished"])
            }
            let shopItems = try Row.fetchAll(db, sql: "SELECT name, price, archived FROM shop_items ORDER BY id").map {
                GameSnapshot.ShopItem(name: $0["name"], price: $0["price"], archived: $0["archived"])
            }
            let badges = try Row.fetchAll(db, sql: "SELECT badge_id, earned_at FROM badges ORDER BY badge_id").map {
                GameSnapshot.Badge(badgeId: $0["badge_id"], earnedAt: $0["earned_at"])
            }
            let gear = try Row.fetchAll(db, sql: "SELECT gear_id, acquired_at FROM gear ORDER BY gear_id").map {
                GameSnapshot.GearItem(gearId: $0["gear_id"], acquiredAt: $0["acquired_at"])
            }
            var meta: [String: String] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT key, value FROM meta WHERE key != 'last_imported_lookup_id'") {
                meta[row["key"]] = row["value"]
            }
            return GameSnapshot.GameRows(
                cards: cards, ledger: ledger, reviews: reviews, runs: runs,
                shopItems: shopItems, badges: badges, gear: gear, meta: meta
            )
        }
    }

    // Replace-all restore of game.sqlite from a snapshot, in one transaction:
    // a mid-import failure rolls the whole thing back and sets lastError
    // (ADR 0009) — nothing half-written. `lastLogId` is the highest id
    // LogStore.replaceAllLookups just created, so syncDeck doesn't re-import
    // restored History as duplicate cards. Old card photos are deleted after
    // the transaction commits, like resetEverything.
    func importSnapshot(_ payload: GameSnapshot.Payload, lastLogId: Int64) {
        let filenames: [String] = writeValue(default: []) { db in
            let oldPhotos = try String.fetchAll(
                db, sql: "SELECT photo_filename FROM cards WHERE photo_filename IS NOT NULL")
            for table in ["reviews", "card_states", "cards", "runs", "bux_ledger", "shop_items", "badges", "gear", "meta"] {
                try db.execute(sql: "DELETE FROM \(table)")
            }

            var cardIds: [String: Int64] = [:]
            for card in payload.cards {
                try db.execute(
                    sql: "INSERT INTO cards (traditional, jyutping, english, benched, created_at) VALUES (?, ?, ?, ?, ?)",
                    arguments: [card.traditional, card.jyutping, card.english, card.benched, card.createdAt]
                )
                let cardId = db.lastInsertedRowID
                cardIds["\(card.traditional)|\(card.jyutping)"] = cardId
                try db.execute(
                    sql: "INSERT INTO card_states (card_id, player, box, due_on) VALUES (?, 'kid', ?, ?)",
                    arguments: [cardId, card.box, card.dueOn]
                )
            }
            for review in payload.reviews {
                guard let cardId = cardIds["\(review.traditional)|\(review.jyutping)"] else {
                    throw GameStoreError.reviewWithoutCard(review.traditional)
                }
                try db.execute(
                    sql: "INSERT INTO reviews (card_id, player, result, reviewed_at) VALUES (?, 'kid', ?, ?)",
                    arguments: [cardId, review.result, review.reviewedAt]
                )
            }
            for entry in payload.ledger {
                try db.execute(
                    sql: "INSERT INTO bux_ledger (amount, reason, created_at) VALUES (?, ?, ?)",
                    arguments: [entry.amount, entry.reason, entry.createdAt]
                )
            }
            for run in payload.runs where run.finished {
                try db.execute(
                    sql: "INSERT INTO runs (run_date, state_json, finished) VALUES (?, ?, 1)",
                    arguments: [run.runDate, run.stateJson]
                )
            }
            for item in payload.shopItems {
                try db.execute(
                    sql: "INSERT INTO shop_items (name, price, archived) VALUES (?, ?, ?)",
                    arguments: [item.name, item.price, item.archived]
                )
            }
            for badge in payload.badges {
                try db.execute(
                    sql: "INSERT INTO badges (badge_id, earned_at) VALUES (?, ?)",
                    arguments: [badge.badgeId, badge.earnedAt]
                )
            }
            for gear in payload.gear {
                try db.execute(
                    sql: "INSERT INTO gear (gear_id, acquired_at) VALUES (?, ?)",
                    arguments: [gear.gearId, gear.acquiredAt]
                )
            }
            for (key, value) in payload.meta where key != "last_imported_lookup_id" {
                try db.execute(sql: "INSERT INTO meta (key, value) VALUES (?, ?)", arguments: [key, value])
            }
            try db.execute(
                sql: "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)",
                arguments: ["last_imported_lookup_id", String(lastLogId)]
            )
            return oldPhotos
        }
        for name in filenames where !photos.delete(filename: name) {
            NSLog("importSnapshot: photo delete failed for %@", name)
        }
    }

    // Full fresh start: wipes the kid's progress across both databases and
    // all card photos. Keeps shop_items (dad-configured). Unlike deleteCard
    // this does NOT guard on an unfinished run — a reset intentionally
    // clears runs too.
    //
    // Clears log.sqlite BEFORE touching game.sqlite: if the app dies
    // mid-reset, an untouched checkpoint means the next syncDeck just
    // re-tries the same history it already saw, rather than resurrecting a
    // "wiped" deck from history that never got cleared.
    func resetEverything(clearing log: LogStore) {
        guard log.clearHistory() else {
            reportError("Couldn't reset — try again.")
            return
        }
        let filenames: [String] = writeValue(default: []) { db in
            let names = try String.fetchAll(
                db, sql: "SELECT photo_filename FROM cards WHERE photo_filename IS NOT NULL")
            // badges and gear go too: the ledger is wiped, so leaving them would
            // mean a re-earned badge pays nothing (it's still "earned") and gear
            // bought with the old wallet stays free.
            for table in ["reviews", "card_states", "cards", "bux_ledger", "runs", "badges", "gear"] {
                try db.execute(sql: "DELETE FROM \(table)")
            }
            try db.execute(
                sql: "INSERT OR REPLACE INTO meta (key, value) VALUES (?, '0')",
                arguments: ["last_imported_lookup_id"])
            // The gear rows just went, so what's equipped must go with them -
            // otherwise the hero keeps wearing gear the kid no longer owns.
            // avatar_id goes too: a reset is a fresh start back to the legacy
            // kid sprite. Driven off GearSlot.allCases, not a hand-written list:
            // forgetting a key here is the bug that has shipped twice.
            let equippedKeys = GearSlot.allCases.map { "'equipped_\($0.rawValue)'" }.joined(separator: ", ")
            try db.execute(sql: "DELETE FROM meta WHERE key IN (\(equippedKeys), 'avatar_id')")
            return names
        }
        for name in filenames where !photos.delete(filename: name) {
            NSLog("resetEverything: photo delete failed for %@", name)
        }
    }

    // MARK: - Review

    func dueCards(on date: String, excluding: Set<Int64>) -> [CardRecord] {
        readValue(default: []) { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.id, c.traditional, c.jyutping, c.english, c.photo_filename, cs.box, cs.due_on
                FROM cards c
                JOIN card_states cs ON cs.card_id = c.id AND cs.player = 'kid'
                WHERE c.benched = 0 AND cs.due_on <= ?
                ORDER BY cs.due_on ASC
                """, arguments: [date])
            return self.hydrateCardRecords(rows, excluding: excluding)
        }
    }

    func nextCards(excluding: Set<Int64>, limit: Int) -> [CardRecord] {
        readValue(default: []) { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.id, c.traditional, c.jyutping, c.english, c.photo_filename, cs.box, cs.due_on
                FROM cards c
                JOIN card_states cs ON cs.card_id = c.id AND cs.player = 'kid'
                WHERE c.benched = 0
                ORDER BY cs.due_on ASC
                """)
            return Array(self.hydrateCardRecords(rows, excluding: excluding).prefix(limit))
        }
    }

    // Returns nil (and sets lastError) when the write failed - the battle
    // must not advance HP on a review that never persisted. On success,
    // returns the authoritative box transition so the caller never has to
    // infer it from a separate read.
    @discardableResult
    func recordReview(cardId: Int64, result: ReviewResult, on date: String) -> ReviewTransition? {
        writeValue(default: nil) { db in
            guard let currentBox = try Int.fetchOne(
                db, sql: "SELECT box FROM card_states WHERE card_id = ? AND player = 'kid'",
                arguments: [cardId]
            ) else { throw GameStoreError.unknownCard(cardId) }

            let newBox = ReviewEngine.nextBox(from: currentBox, result: result)
            let newDueOn = ReviewEngine.nextDueDate(box: currentBox, result: result, today: date)
            let reviewedAt = ISO8601DateFormatter().string(from: Date())

            try db.execute(
                sql: "INSERT INTO reviews (card_id, player, result, reviewed_at) VALUES (?, 'kid', ?, ?)",
                arguments: [cardId, result.rawValue, reviewedAt]
            )
            try db.execute(
                sql: "UPDATE card_states SET box = ?, due_on = ? WHERE card_id = ? AND player = 'kid'",
                arguments: [newBox, newDueOn, cardId]
            )
            return ReviewTransition(result: result, oldBox: currentBox, newBox: newBox)
        }
    }

    // Cards already reviewed today, regardless of what RunState.dealt says -
    // used on Run resume to reconcile a review that committed before a kill
    // wiped out the not-yet-saved dealt list (see TowerEngine.reconcileDealt).
    // reviewed_at is ISO8601 UTC but `date` is a local calendar day, so the
    // day converts to a UTC instant range - a prefix match would miss every
    // early-morning review east of UTC.
    func reviewedCardIds(on date: String) -> Set<Int64> {
        guard let range = Self.utcRange(ofLocalDay: date) else { return [] }
        return readValue(default: []) { db in
            let ids = try Int64.fetchAll(
                db, sql: "SELECT DISTINCT card_id FROM reviews WHERE player = 'kid' AND reviewed_at >= ? AND reviewed_at < ?",
                arguments: [range.start, range.end]
            )
            return Set(ids)
        }
    }

    private static func utcRange(ofLocalDay date: String) -> (start: String, end: String)? {
        guard let dayStart = ReviewEngine.startOfLocalDay(date),
              let dayEnd = Calendar(identifier: .gregorian).date(byAdding: .day, value: 1, to: dayStart) else {
            return nil
        }
        let iso = ISO8601DateFormatter()
        return (iso.string(from: dayStart), iso.string(from: dayEnd))
    }

    // MARK: - Runs

    // Today's unfinished run, for resume. Finished rows are paid history -
    // they never come back through here, and starting a fresh run beside
    // them is allowed (runs repeat freely since schema v2).
    func todaysRun(on date: String) -> (id: Int64, state: RunState)? {
        writeValue(default: nil) { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT id, state_json FROM runs WHERE run_date = ? AND finished = 0 ORDER BY id DESC LIMIT 1",
                arguments: [date]
            ) else { return nil }

            let id: Int64 = row["id"]
            let stateJSON: String = row["state_json"]
            guard let data = stateJSON.data(using: .utf8),
                  let state = try? JSONDecoder().decode(RunState.self, from: data),
                  state.isStructurallyValid else {
                // A corrupt unfinished snapshot would dead-end resume, so it
                // gets cleared - losing one run's progress beats that.
                try db.execute(sql: "DELETE FROM runs WHERE id = ?", arguments: [id])
                self.reportError("Corrupt run state for \(date) - cleared it so a fresh Run can start.")
                return nil
            }
            return (id: id, state: state)
        }
    }

    // One unfinished run at a time is a data invariant (resume must be
    // unambiguous), not a gameplay limit - finished runs don't block.
    func startRun(on date: String, state: RunState) -> Int64? {
        writeValue(default: nil) { db in
            let existing = try Int64.fetchOne(
                db, sql: "SELECT id FROM runs WHERE run_date = ? AND finished = 0", arguments: [date]
            )
            guard existing == nil else { return nil }
            let json = try self.encodeStateJSON(state)
            try db.execute(
                sql: "INSERT INTO runs (run_date, state_json, finished) VALUES (?, ?, 0)",
                arguments: [date, json]
            )
            return db.lastInsertedRowID
        }
    }

    // finished = 0 guard: a finished run's snapshot backs what the ledger
    // already paid (RunSummaryView recomputes from it), so it's immutable.
    func saveRun(id: Int64, state: RunState) {
        write { db in
            let json = try self.encodeStateJSON(state)
            try db.execute(sql: "UPDATE runs SET state_json = ? WHERE id = ? AND finished = 0", arguments: [json, id])
        }
    }

    // Newly earned badge ids - [] on the already-finished path (self-heal
    // callers ignore it) and [] on failure. TowerView's load path re-finishes
    // an ended-but-unfinished run, so this self-heals. The WHERE finished = 0
    // guard makes that self-heal (and badge award) safe to call twice: a run
    // that's already finished is left untouched and pays nothing.
    @discardableResult
    func finishRun(id: Int64, state: RunState) -> [String] {
        writeValue(default: []) { db in
            let json = try self.encodeStateJSON(state)
            try db.execute(
                sql: "UPDATE runs SET state_json = ?, finished = 1 WHERE id = ? AND finished = 0",
                arguments: [json, id]
            )
            guard db.changesCount > 0 else { return [] }

            let createdAt = ISO8601DateFormatter().string(from: Date())
            let payout = state.payoutBreakdown()
            for (amount, reason) in [
                (payout.finish, "run_finish"), (payout.bossBonus, "boss_bonus"), (payout.extensions, "extension"),
            ] where amount != 0 {
                try db.execute(
                    sql: "INSERT INTO bux_ledger (amount, reason, created_at) VALUES (?, ?, ?)",
                    arguments: [amount, reason, createdAt]
                )
            }

            // Same transaction as the payout above: badges and their credit
            // inherit the changesCount > 0 double-pay guard.
            let stats = try self.badgeStats(db, finishing: state)
            let newBadges = try BadgeEngine.eligible(stats).subtracting(self.earnedBadgeIds(db)).sorted()
            for badgeId in newBadges {
                try db.execute(
                    sql: "INSERT INTO badges (badge_id, earned_at) VALUES (?, ?)",
                    arguments: [badgeId, createdAt]
                )
                try db.execute(
                    sql: "INSERT INTO bux_ledger (amount, reason, created_at) VALUES (?, ?, ?)",
                    arguments: [Balance.badgePay, "badge:\(badgeId)", createdAt]
                )
            }
            return newBadges
        }
    }

    // Quitting a Run partway: delete the unfinished row so no summary or
    // payout follows. Pays nothing (contrast finishRun) - abandoning isn't
    // finishing. The finished = 0 guard keeps a paid, finished run immutable,
    // same as saveRun/finishRun. Returns false only if the write itself failed
    // (db not open, or the delete threw), like finishRun - TowerView then keeps
    // the fight on screen rather than lie that the climb ended.
    @discardableResult
    func abandonRun(id: Int64) -> Bool {
        writeValue(default: false) { db in
            try db.execute(sql: "DELETE FROM runs WHERE id = ? AND finished = 0", arguments: [id])
            return true
        }
    }

    // MARK: - Bux + shop

    // The wallet is always the sum of the ledger - never a stored number a
    // crash could half-update.
    private func fetchBalance(_ db: Database) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT COALESCE(SUM(amount), 0) FROM bux_ledger") ?? 0
    }

    func balance() -> Int {
        readValue(default: 0) { db in try self.fetchBalance(db) }
    }

    func credit(_ amount: Int, reason: String) {
        write { db in
            try db.execute(
                sql: "INSERT INTO bux_ledger (amount, reason, created_at) VALUES (?, ?, ?)",
                arguments: [amount, reason, ISO8601DateFormatter().string(from: Date())]
            )
        }
    }

    func shopItems(includeArchived: Bool) -> [ShopItem] {
        readValue(default: []) { db in
            let sql = includeArchived
                ? "SELECT id, name, price, archived FROM shop_items ORDER BY id"
                : "SELECT id, name, price, archived FROM shop_items WHERE archived = 0 ORDER BY id"
            return try Row.fetchAll(db, sql: sql).map { row in
                ShopItem(id: row["id"], name: row["name"], price: row["price"], archived: row["archived"])
            }
        }
    }

    func addShopItem(name: String, price: Int) {
        write { db in
            // A negative price would flip redeem's -price into a credit,
            // silently corrupting the wallet invariant (balance = SUM).
            guard price > 0 else { throw GameStoreError.invalidPrice(price) }
            try db.execute(sql: "INSERT INTO shop_items (name, price) VALUES (?, ?)", arguments: [name, price])
        }
    }

    func archiveShopItem(id: Int64) {
        write { db in
            try db.execute(sql: "UPDATE shop_items SET archived = 1 WHERE id = ?", arguments: [id])
        }
    }

    // Balance check and ledger write happen in one transaction so a crash
    // between them can't spend bux without recording it (or vice versa).
    // The item is re-read by id so a stale ShopItem from an open screen
    // can't charge an old price or redeem something dad already archived.
    // @discardableResult: ShopView relies on lastError to surface a refusal,
    // same as recordReview/finishRun below.
    @discardableResult
    func redeem(item: ShopItem) -> Bool {
        writeValue(default: false) { db in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT name, price FROM shop_items WHERE id = ? AND archived = 0",
                arguments: [item.id]
            ) else { throw GameStoreError.itemUnavailable(item.name) }

            let name: String = row["name"]
            let price: Int = row["price"]
            guard try self.fetchBalance(db) >= price else {
                // The UI disables unaffordable buttons, so landing here means
                // the screen's balance went stale - say so rather than letting
                // the confirm dialog dismiss into silence.
                self.reportError("Not enough CantoBux for \(name).")
                return false
            }
            try db.execute(
                sql: "INSERT INTO bux_ledger (amount, reason, created_at) VALUES (?, ?, ?)",
                arguments: [-price, "redeem:\(name)", ISO8601DateFormatter().string(from: Date())]
            )
            return true
        }
    }

    // MARK: - Gear

    // Same shape as redeem: one txn, re-checked not-owned and re-priced from
    // GearCatalog so a stale Shop screen can't double-buy or charge an old
    // price. Cosmetic only - never touches Balance's combat numbers.
    @discardableResult
    func buyGear(id: String) -> Bool {
        writeValue(default: false) { db in
            guard let gear = GearCatalog.item(id: id) else { throw GameStoreError.unknownGear(id) }

            let alreadyOwned = try Int.fetchOne(db, sql: "SELECT 1 FROM gear WHERE gear_id = ?", arguments: [id]) != nil
            guard !alreadyOwned else {
                self.reportError("Already own \(id).")
                return false
            }

            guard try self.fetchBalance(db) >= gear.price else {
                self.reportError("Not enough CantoBux for \(id).")
                return false
            }

            let createdAt = ISO8601DateFormatter().string(from: Date())
            try db.execute(
                sql: "INSERT INTO gear (gear_id, acquired_at) VALUES (?, ?)", arguments: [id, createdAt])
            try db.execute(
                sql: "INSERT INTO bux_ledger (amount, reason, created_at) VALUES (?, ?, ?)",
                arguments: [-gear.price, "gear:\(id)", createdAt]
            )
            return true
        }
    }

    func ownedGear() -> Set<String> {
        readValue(default: []) { db in Set(try String.fetchAll(db, sql: "SELECT gear_id FROM gear")) }
    }

    func equippedGear() -> [GearSlot: String] {
        readValue(default: [:]) { db in
            var equipped: [GearSlot: String] = [:]
            for slot in GearSlot.allCases {
                if let id = try String.fetchOne(
                    db, sql: "SELECT value FROM meta WHERE key = ?", arguments: ["equipped_\(slot.rawValue)"]
                ) {
                    equipped[slot] = id
                }
            }
            return equipped
        }
    }

    // A nil id unequips (deletes the meta row). Owning the gear is checked
    // inside the same transaction - you can't equip what you don't own.
    func equip(slot: GearSlot, id: String?) {
        let key = "equipped_\(slot.rawValue)"
        write { db in
            guard let id else {
                try db.execute(sql: "DELETE FROM meta WHERE key = ?", arguments: [key])
                return
            }
            let owned = try Int.fetchOne(db, sql: "SELECT 1 FROM gear WHERE gear_id = ?", arguments: [id]) != nil
            guard owned else { throw GameStoreError.gearNotOwned(id) }
            try db.execute(
                sql: "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", arguments: [key, id])
        }
    }

    // MARK: - Avatar

    func avatarId() -> String? {
        readValue(default: nil) { db in
            try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: ["avatar_id"])
        }
    }

    // Free to pick (AvatarCatalog has no price), so this is a plain validated
    // write - an unknown id is reported, never crashes, same contract as
    // buyGear's unknownGear.
    //
    // A nil id picks the shipped kid, which has no catalogue entry because it IS
    // the absence of one: no avatar_id row means render player-kid. Same shape as
    // equip(slot:id:) above, where nil unequips.
    func setAvatar(id: String?) {
        write { db in
            guard let id else {
                try db.execute(sql: "DELETE FROM meta WHERE key = ?", arguments: ["avatar_id"])
                return
            }
            guard AvatarCatalog.item(id: id) != nil else { throw GameStoreError.unknownAvatar(id) }
            try db.execute(
                sql: "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", arguments: ["avatar_id", id])
        }
    }

    // MARK: - Family rewards

    // OFF by default (ADR 0021): the shop is gear-first for a solo player,
    // and dad's real-world Treats only show once this is switched on.
    func familyRewardsEnabled() -> Bool {
        readValue(default: false) { db in
            try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: ["family_rewards_enabled"]) == "1"
        }
    }

    func setFamilyRewardsEnabled(_ on: Bool) {
        write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)",
                arguments: ["family_rewards_enabled", on ? "1" : "0"]
            )
        }
    }
}
