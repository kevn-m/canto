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

    func prepare() async {
        accessState = .loading
        transactionJWS = nil

        let product: Product
        do {
            guard let loaded = try await Product.products(for: [Self.productID]).first else {
                accessState = .needsAttention
                return
            }
            product = loaded
            self.product = loaded
        } catch {
            NSLog("PremiumStore: product load failed")
            accessState = .needsAttention
            return
        }
        offer = Self.makeOffer(from: product)
        startUpdatesTaskIfNeeded()

        for await entitlement in Transaction.currentEntitlements {
            switch entitlement {
            case .verified(let transaction) where transaction.productID == Self.productID:
                transactionJWS = entitlement.jwsRepresentation
                accessState = .entitled
                return
            case .unverified(let transaction, _) where transaction.productID == Self.productID:
                accessState = .needsAttention
                return
            default:
                continue
            }
        }

        // No current entitlement: billing-retry means a subscriber to help,
        // expired/revoked means a plain non-subscriber.
        if let statuses = try? await product.subscription?.status {
            for status in statuses {
                if status.state == .inBillingRetryPeriod {
                    accessState = .needsAttention
                    return
                }
                if case .unverified = status.transaction {
                    accessState = .needsAttention
                    return
                }
            }
        }

        let trialEligible = await product.subscription?.isEligibleForIntroOffer ?? false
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
            NSLog("PremiumStore: restore sync failed")
            await prepare()
            if accessState != .entitled {
                markNeedsAttention()
            }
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
                    await MainActor.run { self.markNeedsAttention() }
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
