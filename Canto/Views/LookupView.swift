import StoreKit
import SwiftUI
import UIKit

struct LookupView: View {
    // Bumped by AppShellView when the Action Button intent fires; each new
    // token starts the mic once. Default 0 for previews/tests.
    var listenRequest: Int = 0

    @State private var query = ""
    @State private var lastHandledListenRequest = 0
    @FocusState private var queryFieldFocused: Bool
    @State private var result: LookupResult?
    @State private var inlineError: String?
    @State private var selectedSenseId: Int64?
    @State private var keptSenseId: Int64?
    @State private var customPickKept = false
    @State private var showVoiceUnavailableAlert = false
    @State private var lastLookupId: Int64?
    @State private var lastLoggedQuery: String?
    @State private var pendingCameraSense: Sense?
    @State private var pickPresentation: PickPresentation = .hidden
    @State private var pickTask: Task<Void, Never>?
    @State private var browsing = false
    @State private var browsedSenses: [Sense] = []
    @State private var showManageSubscriptions = false

    @Environment(PremiumStore.self) private var premiumStore
    private let store = DictionaryStore.shared
    private let logStore = LogStore.shared
    private let photos = CardPhotos()
    private let translator = OnlineTranslator()
    @State private var speaker = CantoneseSpeaker()
    @State private var speechListener = SpeechListener()

    var body: some View {
        LookupContentView(
            query: $query,
            queryFieldFocused: $queryFieldFocused,
            inlineError: inlineError,
            isListening: speechListener.isListening,
            result: result,
            displayedSenses: displayedSenses,
            showMoreVisible: showMoreVisible,
            presentation: pickPresentation,
            selectedSenseId: selectedSenseId,
            keptSenseId: keptSenseId,
            customKept: customPickKept,
            onSubmit: { runLookup(viaVoice: false) },
            onMicTap: toggleListening,
            onTap: listen(to:),
            onKeep: keep,
            onCamera: { pendingCameraSense = $0 },
            onSpeakCharacters: { characters in
                if speaker.voiceAvailable {
                    speaker.speak(characters)
                } else {
                    showVoiceUnavailableAlert = true
                }
            },
            onKeepCustom: keepCustom,
            // Both buttons call purchase(): StoreKit applies the intro offer
            // itself when the account is eligible.
            onStartTrial: { Task { await premiumStore.purchase() } },
            onSubscribe: { Task { await premiumStore.purchase() } },
            onRestore: { Task { await premiumStore.restore() } },
            onManage: { showManageSubscriptions = true },
            onRetry: retryPick,
            onShowMore: showMore,
            onClear: clearLookup
        )
        .premiumManageSheet(isPresented: $showManageSubscriptions, store: premiumStore)
        .alert("Cantonese voice not installed", isPresented: $showVoiceUnavailableAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Download the Cantonese voice in Settings → Accessibility → Spoken Content to hear lookups read aloud.")
        }
        .alert("Voice input unavailable", isPresented: speechErrorBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(speechListener.errorMessage ?? "")
        }
        .onAppear {
            speechListener.onFinish = { text in
                query = text
                runLookup(viaVoice: true)
            }
            handleListenRequest(listenRequest)
        }
        .onChange(of: listenRequest) { _, token in
            handleListenRequest(token)
        }
        .onChange(of: query) { _, _ in
            inlineError = nil
        }
        // Purchase/restore resolving mid-lookup must update the card without
        // a resubmit: re-derive the Pick state for the query on screen. Never
        // clobbers an arrived Pick or an in-flight request.
        .onChange(of: premiumStore.accessState) { _, _ in
            guard let lastLoggedQuery else { return }
            switch pickPresentation {
            case .available, .checking, .hidden:
                return
            default:
                requestPick(for: lastLoggedQuery)
            }
        }
        .onChange(of: speechListener.heardText) { _, newValue in
            if speechListener.isListening {
                query = newValue
            }
        }
        // Battle audio claims .playback; a still-running mic tap (.record)
        // would be yanked out from under the engine when a tab switch lands
        // in the Tower.
        .onDisappear {
            if speechListener.isListening {
                speechListener.cancel()
            }
        }
        .fullScreenCover(item: $pendingCameraSense) { sense in
            CameraPicker { image in
                pendingCameraSense = nil
                if let image {
                    attachPhoto(image, to: sense)
                }
            }
            .ignoresSafeArea()
        }
    }

    // One mic start per token: re-appearing with an already-handled token
    // (an ordinary tab switch back to Lookup) must not re-trigger recording.
    private func handleListenRequest(_ token: Int) {
        guard token != lastHandledListenRequest else { return }
        lastHandledListenRequest = token
        speechListener.start()
    }

    // Snapping a photo before the deck's next sync would leave nothing to
    // attach it to, so this syncs first, then finds the just-created card by
    // (traditional, jyutping) - the same UNIQUE key syncDeck dedupes on.
    private func attachPhoto(_ image: UIImage, to sense: Sense) {
        let gameStore = GameStore.shared
        gameStore.syncDeck(from: logStore)
        guard let cardId = gameStore.deck().first(where: {
            $0.traditional == sense.traditional && $0.jyutping == sense.jyutping
        })?.id else {
            NSLog("attachPhoto: no card for %@ after syncDeck", sense.traditional)
            return
        }
        guard let filename = photos.save(image: image, cardId: cardId) else {
            NSLog("attachPhoto: photo save failed for card %lld", cardId)
            return
        }
        gameStore.setPhoto(cardId: cardId, filename: filename)
    }

    private var speechErrorBinding: Binding<Bool> {
        Binding(
            get: { speechListener.errorMessage != nil },
            set: { if !$0 { speechListener.errorMessage = nil } }
        )
    }

    // The empty-query branch of runLookup is the full reset back to idle —
    // result, Pick, browse list — which brings the sleeping pal back.
    private func clearLookup() {
        query = ""
        runLookup(viaVoice: false)
    }

    private func toggleListening() {
        if speechListener.isListening {
            speechListener.stop()
        } else {
            speechListener.start()
        }
    }

    // A Pick sense that also ranks offline would render twice, and selection
    // (keyed on sense id) would highlight both copies — so the list hides
    // what the Pick already pins. Display-level only; the offline ranking
    // itself is never touched (ADR 0012).
    private var displayedSenses: [Sense] {
        let base = browsing ? browsedSenses : (result?.senses ?? [])
        guard case .available(let pick) = pickPresentation, !pick.senses.isEmpty else { return base }
        let pinnedIds = Set(pick.senses.map(\.id))
        return base.filter { !pinnedIds.contains($0.id) }
    }

    private var showMoreVisible: Bool {
        guard let result else { return false }
        return !browsing && !result.isWordFallback && !result.senses.isEmpty
    }

    private func showMore() {
        // Fetch once, on the tap. Only switch to the browse list if it
        // actually loaded — an empty result means a read error, and blanking
        // the screen is worse than leaving the top-5 up.
        let more = store.browseSenses(lastLoggedQuery ?? "")
        if !more.isEmpty {
            browsedSenses = more
            browsing = true
        }
    }

    private func runLookup(viaVoice: Bool) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            result = nil
            inlineError = nil
            lastLookupId = nil
            lastLoggedQuery = nil
            pickTask?.cancel()
            pickPresentation = .hidden
            customPickKept = false
            browsing = false
            browsedSenses = []
            return
        }
        // Lookups are words; the cap bounds the Google bill per call and the
        // proxy rejects longer anyway (ADR 0031). No query, no log row, no Pick.
        guard trimmed.unicodeScalars.count <= 60 else {
            inlineError = "Keep the lookup under 60 characters."
            return
        }
        // A double-fired onSubmit would log the same intent twice, leaving a
        // phantom "abandoned" row in the miss log — skip exact repeats while
        // their results are still on screen.
        if trimmed == lastLoggedQuery, result != nil { return }
        inlineError = nil
        result = store.lookup(trimmed)
        selectedSenseId = nil
        keptSenseId = nil
        customPickKept = false
        browsing = false
        browsedSenses = []
        lastLookupId = logStore.record(
            heard: trimmed,
            matched: !(result?.senses.isEmpty ?? true),
            viaVoice: viaVoice
        )
        lastLoggedQuery = trimmed

        requestPick(for: trimmed)
    }

    // Retry re-runs only the Pick for the query already on screen — it never
    // creates a second Lookup log row.
    private func retryPick() {
        guard let lastLoggedQuery else { return }
        requestPick(for: lastLoggedQuery)
    }

    // Debug key goes straight to Google; everyone else maps their premium
    // access to a card first and only an entitled JWS makes a request.
    private func requestPick(for trimmed: String) {
        pickTask?.cancel()
        if translator.usesLocalKey {
            pickPresentation = .checking
            startPickRequest(for: trimmed, transactionJWS: nil)
            return
        }
        switch premiumStore.accessState {
        case .loading:
            pickPresentation = .checkingAccess
        case .notSubscribed:
            // A missing offer means StoreKit display data never loaded —
            // show recovery, never a card with a made-up price.
            if let offer = premiumStore.offer {
                pickPresentation = .upsell(offer)
            } else {
                pickPresentation = .subscriptionNeedsAttention
            }
        case .needsAttention:
            pickPresentation = .subscriptionNeedsAttention
        case .entitled:
            guard let jws = premiumStore.transactionJWS, !jws.isEmpty else {
                premiumStore.markNeedsAttention()
                pickPresentation = .subscriptionNeedsAttention
                return
            }
            pickPresentation = .checking
            startPickRequest(for: trimmed, transactionJWS: jws)
        }
    }

    private func startPickRequest(for trimmed: String, transactionJWS: String?) {
        pickTask = Task {
            let outcome = await translator.translate(trimmed, transactionJWS: transactionJWS)
            // A slow answer for the previous word must not pin onto the current
            // one: cancellation catches it, the query check is the belt-and-braces.
            let isCurrent = await MainActor.run { trimmed == lastLoggedQuery }
            guard !Task.isCancelled, isCurrent else { return }
            let characters: String?
            switch outcome {
            case .success(let text):
                characters = text
            case .entitlementRejected:
                await MainActor.run {
                    guard !Task.isCancelled, trimmed == lastLoggedQuery else { return }
                    // The proxy is the entitlement authority: a 401/403 means
                    // the stored JWS is no longer good, so drop it first. But
                    // only if it's still the JWS this request carried — a user
                    // who fixed the subscription mid-flight keeps the fresh one.
                    guard premiumStore.transactionJWS == transactionJWS else { return }
                    premiumStore.markNeedsAttention()
                    pickPresentation = .subscriptionNeedsAttention
                }
                return
            case .quotaExceeded:
                await MainActor.run {
                    guard !Task.isCancelled, trimmed == lastLoggedQuery else { return }
                    pickPresentation = .unavailableToday
                }
                return
            case .unavailable:
                characters = nil
            }
            guard let characters else {
                await MainActor.run {
                    guard !Task.isCancelled, trimmed == lastLoggedQuery else { return }
                    pickPresentation = .unavailable
                }
                return
            }

            let store = store
            let dataTask = Task.detached { () -> (senses: [Sense], derived: DerivedReading?) in
                let senses = store.pickSenses(forCharacters: characters, query: trimmed)
                guard !Task.isCancelled else { return (senses, nil) }
                let derived = senses.isEmpty ? try? store.derivedReading(for: characters) : nil
                return (senses, derived)
            }
            let data = await withTaskCancellationHandler {
                await dataTask.value
            } onCancel: {
                dataTask.cancel()
            }

            await MainActor.run {
                guard !Task.isCancelled, trimmed == lastLoggedQuery else { return }
                pickPresentation = .available(
                    Pick(characters: characters, senses: data.senses, derived: data.derived)
                )
            }
        }
    }

    private func listen(to sense: Sense) {
        if speechListener.isListening {
            speechListener.cancel()
        }
        selectedSenseId = sense.id
        if speaker.voiceAvailable {
            speaker.speak(sense.traditional)
        } else {
            showVoiceUnavailableAlert = true
        }
    }

    // Keeping a different row overwrites the chosen sense — last Keep wins, deliberately.
    private func keep(_ sense: Sense) {
        // A double-fired tap before the row re-renders as Added must not
        // re-write the log and double the coin.
        guard sense.id != keptSenseId else { return }
        guard let lastLookupId else {
            NSLog("keep: no lookup row to attach to; keep dropped for %@", sense.traditional)
            return
        }
        // Only flip to "Added" if the log write persisted — a swallowed failure
        // must not leave a green tick over a card that never reached the deck.
        if logStore.setChosenSense(lookupId: lastLookupId, sense: sense) {
            keptSenseId = sense.id
            SFXPlayer.shared.play(.coin)
        }
    }

    private func keepCustom(_ jyutping: String) {
        guard !customPickKept else { return }
        guard let lastLookupId, case .available(let pick) = pickPresentation else {
            NSLog("keepCustom: no lookup row to attach to; keep dropped")
            return
        }
        if logStore.setChosenCustom(lookupId: lastLookupId, traditional: pick.characters, jyutping: jyutping) {
            customPickKept = true
            SFXPlayer.shared.play(.coin)
        }
    }
}

// The visual half of the screen: fixed query/mic header, then one scroll of
// Pick state + offline Senses. Pure — no lookup, logging, network, audio,
// StoreKit, or camera work — so DesignSnapshotTests can render every state
// with injected data. Not a separate file: it's half of one screen.
struct LookupContentView: View {
    @Binding var query: String
    var queryFieldFocused: FocusState<Bool>.Binding
    let inlineError: String?
    let isListening: Bool
    let result: LookupResult?
    let displayedSenses: [Sense]
    let showMoreVisible: Bool
    let presentation: PickPresentation
    let selectedSenseId: Int64?
    let keptSenseId: Int64?
    let customKept: Bool
    let onSubmit: () -> Void
    let onMicTap: () -> Void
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
    var onShowMore: () -> Void = {}
    var onClear: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var micScale: CGFloat = 1.0
    @State private var micDipGeneration = 0

    var body: some View {
        VStack(spacing: 0) {
            // Idle: the field floats mid-wall — this Spacer balances the one
            // resultsScroll shows when idle. The first result collapses both
            // and the field springs to the top with the results underneath.
            if isIdle { Spacer() }
            header
            if let inlineError {
                Text(inlineError)
                    .font(GameTheme.title(14))
                    .foregroundStyle(GameTheme.red)
                    .frame(maxWidth: .infinity, alignment: isIdle ? .center : .leading)
                    .padding(.horizontal, 24)
                    .padding(.top, 6)
            }
            resultsScroll
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            if isIdle {
                SleepingPalView()
                    .padding(.bottom, 6)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .animation(.spring(response: 0.45, dampingFraction: 0.85), value: isIdle)
        .background(InnBackground())
        // Tapping blank space should dismiss the keyboard, not just move
        // focus — a background tap catcher covers Spacer areas the TextField
        // itself doesn't own.
        .contentShape(Rectangle())
        .onTapGesture { queryFieldFocused.wrappedValue = false }
    }

    // One card row: query field plus the mic. The trailing edge deliberately
    // has room for the future Reverse Lookup direction control — no
    // placeholder rendered now.
    private var header: some View {
        HStack(spacing: 12) {
            // Explicit prompt colour: dark mode draws the default placeholder
            // with vibrancy, which smears against the cream field.
            TextField(
                "", text: $query,
                prompt: Text("Type an English word").foregroundStyle(GameTheme.navy.opacity(0.45))
            )
            .textFieldStyle(GameTextFieldStyle())
            .accessibilityIdentifier("lookup.query")
            .focused(queryFieldFocused)
            .onSubmit(onSubmit)
            .overlay(alignment: .trailing) {
                if !query.isEmpty {
                    Button(action: onClear) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(GameTheme.navy.opacity(0.35))
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Clear search")
                }
            }

            Button(action: onMicTap) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(isListening ? GameTheme.red : GameTheme.gold)
                    .symbolEffect(.pulse, isActive: isListening && !reduceMotion)
                    .scaleEffect(micScale)
                    .frame(width: 44, height: 44)
                    .background {
                        if !reduceMotion {
                            ListeningRings(isListening: isListening)
                        }
                    }
            }
            .accessibilityLabel(isListening ? "Stop listening" : "Start listening")
            // Dip-then-settle needs two transactions or SwiftUI coalesces the
            // writes into no visible change — same split as CardCeremonyView's
            // frameFlash (BattleView.swift). The generation counter stops a
            // rapid re-tap's stale settle from snapping over a fresh dip
            // (BattleView's heroAttackGeneration pattern).
            .onChange(of: isListening) { _, listening in
                guard listening, !reduceMotion else { return }
                micDipGeneration += 1
                let gen = micDipGeneration
                withAnimation(.linear(duration: 0.08)) { micScale = 0.94 }
                Task {
                    try? await Task.sleep(for: .seconds(0.1))
                    guard gen == micDipGeneration else { return }
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.5)) { micScale = 1.0 }
                }
            }
        }
        .padding(.horizontal)
        // Top state clears the InnBackground lanterns (hung at 15% of screen
        // height); centred idle doesn't need the offset.
        .padding(.top, isIdle ? 0 : 72)
    }

    @ViewBuilder
    private var resultsScroll: some View {
        if result != nil || !isHidden {
            ScrollView {
                LookupResultsColumn(
                    result: result,
                    displayedSenses: displayedSenses,
                    showMoreVisible: showMoreVisible,
                    presentation: presentation,
                    selectedSenseId: selectedSenseId,
                    keptSenseId: keptSenseId,
                    customKept: customKept,
                    onTap: onTap,
                    onKeep: onKeep,
                    onCamera: onCamera,
                    onSpeakCharacters: onSpeakCharacters,
                    onKeepCustom: onKeepCustom,
                    onStartTrial: onStartTrial,
                    onSubscribe: onSubscribe,
                    onRestore: onRestore,
                    onManage: onManage,
                    onRetry: onRetry,
                    onShowMore: onShowMore
                )
            }
            .scrollDismissesKeyboard(.interactively)
        } else {
            Spacer()
        }
    }

    private var isHidden: Bool {
        if case .hidden = presentation { return true }
        return false
    }

    // Nothing looked up yet: no offline result and no Pick activity.
    private var isIdle: Bool { result == nil && isHidden }
}

// Two faint rings that expand outward once when listening starts, behind the
// mic button. Starts expanded (invisible) so nothing shows at rest; the reset
// and the animated expansion sit in separate transactions or SwiftUI
// coalesces them into no visible change — same split as CardCeremonyView's
// frameFlash (BattleView.swift).
private struct ListeningRings: View {
    let isListening: Bool
    @State private var expanded = true
    @State private var generation = 0

    var body: some View {
        ZStack {
            ring(color: GameTheme.gold)
            ring(color: GameTheme.red)
        }
        .allowsHitTesting(false)
        .onChange(of: isListening) { _, listening in
            guard listening else { return }
            generation += 1
            let gen = generation
            expanded = false
            Task {
                try? await Task.sleep(for: .seconds(0.02))
                guard gen == generation else { return }
                withAnimation(.easeOut(duration: 0.6)) { expanded = true }
            }
        }
    }

    private func ring(color: Color) -> some View {
        Circle()
            .strokeBorder(color.opacity(0.5), lineWidth: 2)
            .frame(width: 44, height: 44)
            .scaleEffect(expanded ? 1.8 : 1.0)
            .opacity(expanded ? 0 : 0.6)
    }
}

// The pal asleep by the hearth while the inn is quiet: slow breathing, sleep
// bubbles bobbing with the breath. Decoration only — never intercepts touches.
private struct SleepingPalView: View {
    @State private var breathing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let sprite = SpriteArt.image(named: "pal-dragonling-sleep") {
            Image(uiImage: sprite)
                .resizable()
                .interpolation(.none)
                .frame(width: 104, height: 104)
                .scaleEffect(x: breathing ? 1.02 : 1.0, y: breathing ? 1.05 : 0.99, anchor: .bottom)
                .overlay(alignment: .topLeading) {
                    bubble(size: 6, x: 22, y: 26)
                    bubble(size: 9, x: 10, y: 8)
                }
                .onAppear {
                    guard !reduceMotion else { return }
                    withAnimation(.easeInOut(duration: 2.4).repeatForever(autoreverses: true)) {
                        breathing = true
                    }
                }
        }
    }

    private func bubble(size: CGFloat, x: CGFloat, y: CGFloat) -> some View {
        Circle()
            .fill(GameTheme.sky)
            .overlay(Circle().strokeBorder(GameTheme.navy, lineWidth: 1.5))
            .frame(width: size, height: size)
            .offset(x: x, y: y + (breathing ? -4 : 3))
    }
}

// One lookup's content: Pick state card, offline Senses, Show more. Split
// from LookupContentView's ScrollView so DesignSnapshotTests can render it
// bare — ImageRenderer draws ScrollView as a sliver and TextField as a
// no-entry placeholder (the repo's known traps), so the header and scroll
// chrome are device-verified instead.
struct LookupResultsColumn: View {
    let result: LookupResult?
    let displayedSenses: [Sense]
    let showMoreVisible: Bool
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
    var onShowMore: () -> Void = {}

    var body: some View {
        LazyVStack(spacing: 10) {
            PickSectionView(
                presentation: presentation,
                selectedSenseId: selectedSenseId,
                keptSenseId: keptSenseId,
                customKept: customKept,
                onTap: onTap,
                onKeep: onKeep,
                onCamera: onCamera,
                onSpeakCharacters: onSpeakCharacters,
                onKeepCustom: onKeepCustom,
                onStartTrial: onStartTrial,
                onSubscribe: onSubscribe,
                onRestore: onRestore,
                onManage: onManage,
                onRetry: onRetry
            )
            .modifier(PickArrivalAnimator(isAvailable: isPickAvailable))
            if let result {
                if result.senses.isEmpty {
                    // The Pick/upsell/failure card above stays visible; this
                    // only describes the bundled dictionary.
                    Text("No offline results")
                        .font(GameTheme.title(20))
                        .foregroundStyle(GameTheme.cream.opacity(0.7))
                        .padding(.top, 40)
                } else {
                    ForEach(displayedSenses) { sense in
                        LookupResultRowView(
                            sense: sense,
                            selectedSenseId: selectedSenseId,
                            keptSenseId: keptSenseId,
                            onTap: onTap,
                            onKeep: onKeep,
                            onCamera: onCamera
                        )
                        .padding(.horizontal)
                    }
                    if showMoreVisible {
                        Button(action: onShowMore) {
                            Text("Show more")
                                .font(GameTheme.title(16))
                                .frame(maxWidth: .infinity, alignment: .center)
                                .foregroundStyle(GameTheme.cream.opacity(0.65))
                        }
                        .accessibilityLabel("Show more results")
                    }
                }
            }
            // Breathing room above the floating tab bar.
            Color.clear.frame(height: 24)
        }
        .padding(.top, 6)
    }

    private var isPickAvailable: Bool {
        if case .available = presentation { return true }
        return false
    }
}

// Drives the Pick card's arrival: a 12pt rise while fading in, only for the
// moment `presentation` becomes `.available` — every other state swap is
// left alone so it doesn't compete for attention. Same init-then-onAppear
// settle idiom as CardCeremonyView (BattleView.swift): the card starts in
// its arrived state, and only the transition into `.available` re-triggers it.
private struct PickArrivalAnimator: ViewModifier {
    let isAvailable: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var arrived = true
    @State private var generation = 0

    func body(content: Content) -> some View {
        content
            .offset(y: isAvailable && !reduceMotion && !arrived ? 12 : 0)
            .opacity(isAvailable && !arrived ? 0 : 1)
            // Reset and animate in separate transactions or SwiftUI coalesces
            // arrived true→false→true into no visible change — same split as
            // CardCeremonyView's frameFlash (BattleView.swift). The generation
            // counter stops a superseded arrival's sleep from stomping the
            // next Pick's entrance on a quick resubmit/Retry.
            .onChange(of: isAvailable) { _, available in
                generation += 1
                guard available else {
                    arrived = true
                    return
                }
                let gen = generation
                arrived = false
                Task {
                    try? await Task.sleep(for: .seconds(0.02))
                    guard gen == generation else { return }
                    withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(response: 0.35, dampingFraction: 0.82)) {
                        arrived = true
                    }
                }
            }
    }
}
