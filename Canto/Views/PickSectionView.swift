import SwiftUI

// StoreKit display data, pre-formatted by whoever owns the product. Kept
// beside the view because it's presentation, not domain persistence.
struct PremiumOffer: Equatable {
    let displayName: String
    let displayPrice: String
    let billingPeriod: String
    let trialText: String?
}

// The one value LookupView hands PickSectionView. Replaces the old
// pick + pickPending pair, whose combinations included impossible states.
enum PickPresentation {
    case hidden
    case checkingAccess
    case checking
    case available(Pick)
    case upsell(PremiumOffer)
    case subscriptionNeedsAttention
    case unavailable
    case unavailableToday
}

// The Google-backed suggestion, pinned above the offline list, plus every
// access/failure card that can stand in for it (ADR 0031). Extracted so
// DesignSnapshotTests can render each state without owning an
// OnlineTranslator or firing a network Task (ImageRenderer runs onAppear).
// "Offline results" in this file's copy always means the bundled dictionary
// Senses below the card — never a diagnosis of subscription state.
struct PickSectionView: View {
    let presentation: PickPresentation
    let selectedSenseId: Int64?
    let keptSenseId: Int64?
    let customKept: Bool
    let onTap: (Sense) -> Void
    let onKeep: (Sense) -> Void
    let onCamera: (Sense) -> Void
    let onSpeakCharacters: (String) -> Void
    let onKeepCustom: (String) -> Void
    var onStartTrial: () -> Void = {}
    var onSubscribe: () -> Void = {}
    var onRestore: () -> Void = {}
    var onManage: () -> Void = {}
    var onRetry: () -> Void = {}

    @State private var showingEditor = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch presentation {
            case .hidden:
                EmptyView()
            case .checkingAccess:
                statusCard("Checking Pick access…", spinning: true)
            case .checking:
                checkingSkeleton
            case .available(let pick):
                availableContent(pick)
            case .upsell(let offer):
                upsellCard(offer)
            case .subscriptionNeedsAttention:
                attentionCard
            case .unavailable:
                unavailableCard
            case .unavailableToday:
                quotaCard
            }
        }
        .padding(.horizontal)
        .padding(.top, 4)
        // Collapse the editor when a new Pick arrives - a fresh unmapped word
        // must not inherit the open editor from the last one (no silent state
        // transitions), and "Keep anyway" stays a deliberate opt-in.
        .onChange(of: currentPickCharacters) { _, _ in showingEditor = false }
    }

    private var currentPickCharacters: String? {
        if case .available(let pick) = presentation { return pick.characters }
        return nil
    }

    @ViewBuilder
    private func availableContent(_ pick: Pick) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if pick.senses.isEmpty {
                unmappedRow(pick)
            } else {
                ForEach(pick.senses) { sense in
                    LookupResultRowView(
                        sense: sense,
                        selectedSenseId: selectedSenseId,
                        keptSenseId: keptSenseId,
                        onTap: onTap,
                        onKeep: onKeep,
                        onCamera: onCamera,
                        pickStyled: true
                    )
                }
            }
        }
    }

    // The feature is the Pick (glossary), not "Google" — a sky-blue Google
    // label read as a sponsored ad. The quiet caption satisfies Cloud
    // Translation's mandatory attribution (docs.cloud.google.com/translate/
    // attribution) without making it the branding.
    private var pickBadge: some View {
        Label("Pick", systemImage: "sparkles")
            .font(GameTheme.title(12))
            .foregroundStyle(GameTheme.gold)
    }

    @ViewBuilder
    private func unmappedRow(_ pick: Pick) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    pickBadge
                    Text(pick.characters)
                        .font(.system(size: pick.characters.count > 8 ? 26 : 40, weight: .bold))
                        .foregroundStyle(GameTheme.navy)
                        .fixedSize(horizontal: false, vertical: true)
                    if let derived = pick.derived, derived.hasAnyReading {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(derived.joined)
                                .font(.system(size: 14, weight: .medium, design: .rounded))
                                .italic()
                                .foregroundStyle(GameTheme.lavender)
                            Text("unconfirmed — check by ear before keeping")
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .foregroundStyle(GameTheme.lavender.opacity(0.7))
                        }
                    } else {
                        Text("No reading yet")
                            .font(.system(size: 14, weight: .medium, design: .rounded))
                            .foregroundStyle(GameTheme.lavender)
                    }
                }
                Spacer()
                Button {
                    onSpeakCharacters(pick.characters)
                } label: {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(GameTheme.gold)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Speak")

                if customKept {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(GameTheme.green)
                        .accessibilityLabel("Added")
                } else {
                    Button("Keep anyway") {
                        showingEditor.toggle()
                    }
                    .buttonStyle(GameButtonStyle(compact: true))
                }
            }

            if showingEditor, !customKept {
                PickEditorView(
                    characters: pick.characters,
                    segments: pick.derived?.segments ?? [],
                    onSpeak: onSpeakCharacters,
                    onKeep: { jyutping in
                        onKeepCustom(jyutping)
                        showingEditor = false
                    }
                )
            }

            Text("translated by Google")
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .foregroundStyle(GameTheme.navy.opacity(0.4))
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .cardFrame(gilded: true)
        .goldPulse(on: customKept)
        .contentShape(Rectangle())
        .onTapGesture { onSpeakCharacters(pick.characters) }
    }

    // A fixed-height skeleton standing in for the Pick card while the request
    // is in flight, with a gold highlight sweeping across it once per cycle.
    // Reduce Motion drops the sweep for the same static ProgressView the
    // checkingAccess card already uses.
    private var checkingSkeleton: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 10) {
                skeletonBar(width: 60, height: 14)
                skeletonBar(width: 140, height: 30)
                skeletonBar(width: 110, height: 14)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if reduceMotion {
                ProgressView()
                    .tint(GameTheme.gold)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
        .frame(height: 96)
        .cardFrame(gilded: true)
        .overlay {
            if !reduceMotion {
                CheckingShimmer()
                    .clipShape(RoundedRectangle(cornerRadius: 18))
            }
        }
        .accessibilityLabel("Checking Pick…")
    }

    private func skeletonBar(width: CGFloat, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 4)
            .fill(GameTheme.navy.opacity(0.12))
            .frame(width: width, height: height)
    }

    private func statusCard(_ message: String, spinning: Bool) -> some View {
        HStack(spacing: 10) {
            if spinning {
                ProgressView()
                    .tint(GameTheme.gold)
            }
            Text(message)
                .font(GameTheme.title(15))
                .foregroundStyle(GameTheme.navy.opacity(0.75))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .cardFrame(gilded: true)
    }

    private func upsellCard(_ offer: PremiumOffer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            pickBadge
            Text(offer.trialText == nil ? "Unlock the Pick" : "Try the Pick")
                .font(GameTheme.title(20))
                .foregroundStyle(GameTheme.navy)
            if let trialText = offer.trialText {
                Text("\(trialText), then \(offer.displayPrice)/\(offer.billingPeriod)")
                    .font(.system(size: 15, weight: .medium, design: .rounded))
                    .foregroundStyle(GameTheme.navy.opacity(0.75))
            } else {
                Text("\(offer.displayPrice)/\(offer.billingPeriod)")
                    .font(.system(size: 15, weight: .medium, design: .rounded))
                    .foregroundStyle(GameTheme.navy.opacity(0.75))
            }
            Text("Includes Reverse Lookup.")
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundStyle(GameTheme.navy.opacity(0.6))
            HStack(spacing: 10) {
                Button(offer.trialText == nil ? "Subscribe" : "Start free trial") {
                    offer.trialText == nil ? onSubscribe() : onStartTrial()
                }
                .buttonStyle(GameButtonStyle(compact: true))
                Button("Restore", action: onRestore)
                    .font(GameTheme.title(14))
                    .foregroundStyle(GameTheme.navy.opacity(0.6))
            }
            // App Review requires both links on any auto-renew paywall.
            HStack(spacing: 12) {
                Link("Terms of Use", destination: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
                Link("Privacy Policy", destination: URL(string: "https://kevn-m.github.io/jyutkeep/privacy/")!)
            }
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .foregroundStyle(GameTheme.navy.opacity(0.5))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .cardFrame(gilded: true)
    }

    private var attentionCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Subscription needs attention")
                .font(GameTheme.title(17))
                .foregroundStyle(GameTheme.navy)
            HStack(spacing: 10) {
                Button("Restore", action: onRestore)
                    .buttonStyle(GameButtonStyle(compact: true))
                Button("Manage", action: onManage)
                    .font(GameTheme.title(14))
                    .foregroundStyle(GameTheme.navy.opacity(0.6))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .cardFrame(gilded: true)
    }

    private var unavailableCard: some View {
        HStack(spacing: 10) {
            Text("Pick unavailable — offline results shown")
                .font(GameTheme.title(14))
                .foregroundStyle(GameTheme.navy.opacity(0.75))
            Spacer(minLength: 0)
            Button("Retry", action: onRetry)
                .buttonStyle(GameButtonStyle(compact: true))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .cardFrame(gilded: true)
    }

    // No Retry on purpose: the daily character quota resets on Google's
    // clock, not the player's taps (ADR 0031).
    private var quotaCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Pick unavailable today")
                .font(GameTheme.title(16))
                .foregroundStyle(GameTheme.navy)
            Text("Offline results are still available.")
                .font(.system(size: 14, weight: .medium, design: .rounded))
                .foregroundStyle(GameTheme.navy.opacity(0.7))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .cardFrame(gilded: true)
    }
}

// A gold band sweeping left to right across the checking skeleton, once per
// cycle, repeating for as long as the request is in flight.
private struct CheckingShimmer: View {
    @State private var swept = false

    var body: some View {
        GeometryReader { geo in
            LinearGradient(
                colors: [.clear, GameTheme.gold.opacity(0.35), .clear],
                startPoint: .leading, endPoint: .trailing
            )
            .frame(width: geo.size.width * 0.5)
            .offset(x: swept ? geo.size.width : -geo.size.width * 0.5)
            .onAppear {
                withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) {
                    swept = true
                }
            }
        }
        .allowsHitTesting(false)
    }
}

// Manage sheet plus a state re-check when it closes, shared by Lookup and
// Settings: a resubscribe inside the sheet can beat the Transaction.updates
// event (sandbox delays it for minutes), leaving needsAttention stuck.
extension View {
    func premiumManageSheet(isPresented: Binding<Bool>, store: PremiumStore) -> some View {
        manageSubscriptionsSheet(isPresented: isPresented)
            .onChange(of: isPresented.wrappedValue) { _, showing in
                if !showing { Task { await store.prepare() } }
            }
    }
}
