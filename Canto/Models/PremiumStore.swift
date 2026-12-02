import Observation
import StoreKit

enum PremiumAccessState: Equatable {
    case loading
    case entitled
    case notSubscribed(trialEligible: Bool)
    case needsAttention
}

// One StoreKit owner for the whole app (injected from AppShellView). The
// invariant is bidirectional: `.entitled` requires a non-empty transactionJWS
// and every other state requires nil — the JWS is what the proxy trusts, so
// it must never outlive the entitlement that produced it.
@MainActor @Observable final class PremiumStore {
    static let shared = PremiumStore()
    static let productID = "com.kevinmok.jyutkeep.pick.monthly"

    private(set) var accessState: PremiumAccessState = .loading
    private(set) var offer: PremiumOffer?
    private(set) var transactionJWS: String?
    private(set) var isWorking = false

    // Lives for the app's lifetime on the shared instance, so the updates
    // task is never cancelled (a main-actor property is unreachable from
    // deinit anyway).
    private var product: Product?
    private var updatesTask: Task<Void, Never>?
    // prepare() has several triggers (launch, purchase, restore, manage-sheet
    // close, Transaction.updates). Overlapping runs resolve in finish order,
    // not start order, so each run commits only while it is still the newest
    // (BattleView's heroAttackGeneration pattern).
    private var prepareGeneration = 0

    func prepare() async {
        prepareGeneration += 1
        let gen = prepareGeneration
        accessState = .loading
        transactionJWS = nil
        #if DEBUG
        switch HarnessOverrides.premium {
        case "entitled":
            transactionJWS = HarnessOverrides.fakeJWS
            accessState = .entitled
            return
        case "none":
            accessState = .notSubscribed(trialEligible: true)
            return
        default:
            break
        }
        #endif
        startUpdatesTaskIfNeeded()

        // Entitlements first: they're cached on-device and work offline. A
        // subscriber must never see needsAttention just because the App Store
        // catalogue fetch failed — that check needs the network, this doesn't.
        for await entitlement in Transaction.currentEntitlements {
            switch entitlement {
            case .verified(let transaction) where transaction.productID == Self.productID:
                guard gen == prepareGeneration else { return }
                transactionJWS = entitlement.jwsRepresentation
                accessState = .entitled
                return
            case .unverified(let transaction, _) where transaction.productID == Self.productID:
                guard gen == prepareGeneration else { return }
                NSLog("PremiumStore: unverified entitlement")
                accessState = .needsAttention
                return
            default:
                continue
            }
        }

        let product: Product
        do {
            guard let loaded = try await Product.products(for: [Self.productID]).first else {
                guard gen == prepareGeneration else { return }
                NSLog("PremiumStore: product missing from catalogue")
                accessState = .needsAttention
                return
            }
            product = loaded
            self.product = loaded
        } catch {
            guard gen == prepareGeneration else { return }
            NSLog("PremiumStore: product load failed: %@", error.localizedDescription)
            accessState = .needsAttention
            return
        }
        offer = Self.makeOffer(from: product)

        // No current entitlement: billing-retry means a subscriber to help,
        // expired/revoked means a plain non-subscriber. A status-fetch error
        // falls through to the paywall on purpose — the safest wrong answer.
        if let statuses = try? await product.subscription?.status {
            for status in statuses {
                if status.state == .inBillingRetryPeriod {
                    guard gen == prepareGeneration else { return }
                    NSLog("PremiumStore: subscription in billing retry")
                    accessState = .needsAttention
                    return
                }
                if case .unverified = status.transaction {
                    guard gen == prepareGeneration else { return }
                    NSLog("PremiumStore: unverified subscription status")
                    accessState = .needsAttention
                    return
                }
            }
        }

        let trialEligible = await product.subscription?.isEligibleForIntroOffer ?? false
        guard gen == prepareGeneration else { return }
        accessState = .notSubscribed(trialEligible: trialEligible)
    }

    func purchase() async {
        guard !isWorking else { return }
        guard let product else {
            markNeedsAttention()
            return
        }
        isWorking = true
        defer { isWorking = false }
        do {
            switch try await product.purchase() {
            case .success(.verified(let transaction)) where transaction.productID == Self.productID:
                await transaction.finish()
                await prepare()
            case .success(.verified), .userCancelled, .pending:
                break
            case .success(.unverified):
                markNeedsAttention()
            @unknown default:
                break
            }
        } catch {
            NSLog("PremiumStore: purchase failed")
            markNeedsAttention()
        }
    }

    func restore() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            try await AppStore.sync()
            await prepare()
        } catch {
            // Sync failing (network blip, cancelled sign-in sheet) is not
            // evidence of a broken subscription: keep whatever the local
            // entitlements say. A never-subscribed user who taps Restore out
            // of curiosity must land back on the paywall, not needsAttention.
            NSLog("PremiumStore: restore sync failed")
            await prepare()
        }
    }

    func markNeedsAttention() {
        transactionJWS = nil
        accessState = .needsAttention
    }

    private func startUpdatesTaskIfNeeded() {
        guard updatesTask == nil else { return }
        updatesTask = Task { [weak self] in
            for await update in Transaction.updates {
                guard let self else { return }
                switch update {
                case .verified(let transaction) where transaction.productID == Self.productID:
                    await transaction.finish()
                    await self.prepare()
                case .unverified(let transaction, _) where transaction.productID == Self.productID:
                    self.markNeedsAttention()
                default:
                    continue
                }
            }
        }
    }

    // StoreKit's localised values only — a hardcoded price or "7 days" would
    // go stale the moment ASC pricing changes (tech-plan external values).
    static func makeOffer(from product: Product) -> PremiumOffer {
        var trialText: String?
        if let intro = product.subscription?.introductoryOffer, intro.paymentMode == .freeTrial {
            trialText = "\(intro.period.formatted()) free"
        }
        return PremiumOffer(
            displayName: product.displayName,
            displayPrice: product.displayPrice,
            billingPeriod: "month",
            trialText: trialText
        )
    }
}

private extension Product.SubscriptionPeriod {
    // StoreKit reports a P1W trial as 7 days; the approved card copy says
    // "1 week free", so whole weeks are normalised up.
    func formatted() -> String {
        var count = value
        var unitName: String
        switch unit {
        case .day: unitName = "day"
        case .week: unitName = "week"
        case .month: unitName = "month"
        case .year: unitName = "year"
        @unknown default: unitName = "period"
        }
        if unitName == "day", count % 7 == 0, count > 0 {
            count = count / 7
            unitName = "week"
        }
        return count == 1 ? "1 \(unitName)" : "\(count) \(unitName)s"
    }
}
