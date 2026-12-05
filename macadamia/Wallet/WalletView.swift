import CashuSwift
import SwiftData
import SwiftUI
import OSLog

fileprivate let walletLogger = Logger(subsystem: "macadamia", category: "WalletView")

@MainActor
struct WalletView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var nostrService: NostrService
    @AppStorage("nostrAutoConnectEnabled") private var autoConnectEnabled: Bool = true
    
    @Query(filter: #Predicate<Wallet> { wallet in
        wallet.active == true
    }) private var wallets: [Wallet]

    @Query private var nostrKeys: [NostrKeypair]

    @State var showAlert: Bool = false
    @State var currentAlert: AlertDetail?
    @State private var processedMessageIds = Set<String>()
    @State private var supportedPaymentMethods: [CashuSwift.Mint.Info.PaymentMethod]?

    @Binding var urlState: URLState?
    @Binding var pendingNavigation: Destination?
    
    private let buttonCornerRadius = 20.0
    
    enum Destination: Identifiable, Hashable {
        case mint
        case send
        case sendFromMessages(mintID: UUID, amount: Int, memo: String)
        case receive(urlString: String?)
        case melt(invoice: String?)
        case offer(String)
        case reqPay(req: CashuSwift.PaymentRequest)
        case reqView
        case contactless
        case lnurl(userInput: String)
        case payeeInput
        case onchain(request: String)

        var id: String {
            switch self {
            case .mint:
                return "mint"
            case .send:
                return "send"
            case .sendFromMessages(let mintID, let amount, _):
                return "send_\(mintID)_\(amount)"
            case .receive(let urlString):
                return "receive_\(urlString ?? "nil")"
            case .melt:
                return "melt"
            case .offer(let offer):
                return "offer_\(offer)"
            case .reqPay(_):
                return "reqPay"
            case .reqView:
                return "reqView"
            case .contactless:
                return "contactless"
            case .lnurl(_):
                return "lnurl"
            case .payeeInput:
                return "payeeInput"
            case .onchain(let request):
                return "onchain_\(request)"
            }
        }
    }
    
    @State private var navigationDestination: Destination?
    @State private var navigationPath = NavigationPath()

    static let buttonPadding: CGFloat = 1
    
    init(urlState: Binding<URLState?>, pendingNavigation: Binding<Destination?>) {
        self._urlState = urlState
        self._pendingNavigation = pendingNavigation
    }
    
    private var activeWallet:Wallet? {
        wallets.first
    }

    private var visibleMints:[Mint] {
        activeWallet?.mints.filter { !$0.hidden } ?? []
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            VStack {
                Spacer(minLength: 40)
                ZStack(alignment: .top) {
                    // Event list comes first to be visually behind the balance card
                    EventList(style: .minimal)
                        .padding(.horizontal, 40)
                        .safeAreaPadding(EdgeInsets(top: 180, leading: 0, bottom: 0, trailing: 0))
                    
                    BalanceCarousel()
                        .onAppear(perform: {
                            // quick sanity check for uniqueness of C across list of proofs
                            guard let activeWallet else {
//                                logger.warning("""
//                                               wallet view appeared with no activeWallet. \
//                                               this will give undefined behaviour.
//                                               """)
                                return
                            }
                        let uniqueCs = Set(activeWallet.proofs.map( { $0.C }))
                        if uniqueCs.count != activeWallet.proofs.count {
                            logger.critical("Wallet seems to contain duplicate proofs.")
                        }
                    })
                }
                HStack(alignment: .center) {
                    // MARK: BUTTON "RECEIVE" -
                    Templates.Menu(
                        configuration: {
                            $0.popoverAnchor = .bottom
                            $0.originAnchor = .top
                            $0.backgroundColor = Color.black.opacity(0.5)
                        }
                    ) {
                        Templates.MenuItem {
                            navigationDestination = .reqView
                        } label: { fade in
                            menuButtonLabel(title: String(localized: "Request"),
                                            subtitle: String(localized: "Create Payment Request"),
                                            imageSystemName: "wallet.pass",
                                            fade: fade)
                        }
                        .background(Color.black)
                        Templates.MenuItem {
                            navigationDestination = .receive(urlString: nil)
                        } label: { fade in
                            menuButtonLabel(title: String(localized: "Ecash"),
                                            subtitle: String(localized: "Scan or paste a token"),
                                            imageSystemName: "qrcode",
                                            fade: fade)
                        }
                        .background(Color.black)
                        Templates.MenuItem {
                            navigationDestination = .mint
                        } label: { fade in
                            menuButtonLabel(title: String(localized: "Deposit"),
                                            subtitle: String(localized: "Add funds"),
                                            imageSystemName: "bolt.fill",
                                            fade: fade)
                        }
                        .background(Color.black)
                    } label: { fade in
                        menuLabel(imageName: "arrow.down", text: String(localized: "Receive"), fade: fade)
                    }
                    
                    // MARK: - SCANNER
                    InputViewModalButton(inputTypes: [.bolt11Invoice, .bolt12Offer, .token, .creq, .lightningAddress, .lnurlPay, .merchantCode, .bitcoinAddress]) {
                        Image(systemName: "qrcode")
                            .font(.largeTitle)
                            .padding(16)
                            .background(Color.secondary.opacity(0.3))
                            .cornerRadius(buttonCornerRadius)
                            .overlay(
                                RoundedRectangle(cornerRadius: buttonCornerRadius)
                                    .stroke(
                                        LinearGradient(
                                            colors: [Color.gray.opacity(0.6), Color.gray.opacity(0.2)],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        ),
                                        lineWidth: 1
                                    )
                            )
                    } onResult: { result in
                        switch result.type {
                        case .bolt11Invoice:
                            navigationDestination = .melt(invoice: result.payload)
                        case .bolt12Offer:
                            navigationDestination = .offer(result.payload)
                        case .token:
                            navigationDestination = .receive(urlString: result.payload)
                        case .creq:
                            do {
                                let req = try parsePaymentRequest(result.payload)
                                navigationDestination = .reqPay(req: req)
                            } catch {
                                displayAlert(alert: AlertDetail(with: error))
                            }
                        case .lightningAddress, .lnurlPay, .merchantCode:
                            // merchantCode payload is already converted to a lightning address
                            navigationDestination = .lnurl(userInput: result.payload)
                        case .bitcoinAddress:
                            navigationDestination = .onchain(request: result.payload)
                        default:
                            // TODO: ADD LOGGING
                            break
                        }
                    }

                    // MARK: BUTTON "SEND" -
                    Templates.Menu(
                        configuration: {
                            $0.popoverAnchor = .bottom
                            $0.originAnchor = .top
                            $0.backgroundColor = Color.black.opacity(0.5)
                        }
                    ) {
                        Templates.MenuItem {
                            navigationDestination = .contactless
                        } label: { fade in
                            menuButtonLabel(title: String(localized: "Contactless"),
                                            subtitle: String(localized: "Pay a terminal using NFC"),
                                            imageSystemName: "wave.3.right",
                                            fade: fade)
                        }
                        .background(Color.black)
                        Templates.MenuItem {
                            navigationDestination = .send
                        } label: { fade in
                            menuButtonLabel(title: String(localized: "Ecash"),
                                            subtitle: String(localized: "Create Token to Share"),
                                            imageSystemName: "banknote",
                                            fade: fade)
                        }
                        .background(Color.black)
                        Templates.MenuItem {
                            navigationDestination = .payeeInput
                        } label: { fade in
                            menuButtonLabel(title: String(localized: "Withdraw"),
                                            subtitle: String(localized: "Pay Out"),
                                            imageSystemName: "bolt.fill",
                                            fade: fade)
                        }
                        .background(Color.black)
                    } label: { fade in
                        menuLabel(imageName: "arrow.up", text: String(localized: "Send"), fade: fade)
                    }
                }
                .padding(EdgeInsets(top: 20, leading: 16, bottom: 40, trailing: 16))
            }
            // Keep event destinations alive when a completed deposit hides its pending row.
            .navigationDestination(for: EventList.Destination.self) { destination in
                switch destination {
                case .all: EventList(style: .full)
                case .event(let group): EventList.destination(for: group)
                }
            }
            .navigationDestination(item: $navigationDestination) { destination in
                switch destination {
                case .mint:
                    depositDestination
                case .send:
                    SendView()
                case .sendFromMessages(let mintID, let amount, let memo):
                    SendView(mintID: mintID, amount: amount, memo: memo)
                case .receive(let urlString):
                    RedeemContainerView(tokenString: urlString)
                case .melt(let invoice):
                    MeltView(invoice: invoice)
                case .offer(let offer):
                    MeltView(offer: offer)
                case .reqPay(req: let req):
                    RequestPay(paymentRequest: req)
                case .reqView:
                    RequestView()
                case .contactless:
                    Contactless()
                case .lnurl(userInput: let userInput):
                    LNURLPayView(userInput: userInput)
                case .payeeInput:
                    PayeeInputView()
                case .onchain(let request):
                    OnchainMeltView(request: request)
                }
            }
            .onChange(of: urlState) { oldValue, newValue in
                print("url state var did change to \(newValue?.url ?? "nil")")
                if let newValue {
                    navigationDestination = .receive(urlString: newValue.url)
                    urlState = nil
                }
            }
            .onChange(of: pendingNavigation) { _, newValue in
                if let destination = newValue {
                    navigationDestination = destination
                    pendingNavigation = nil
                }
            }
            .onChange(of: nostrService.receivedEcashMessages) { _, newMessages in
                processNewEcashMessages(newMessages)
            }
            .onAppear {
                connectNostrIfConfigured()
            }
            .onChange(of: nostrKeys) { _, _ in
                // Fires when the legacy-key migrator or a new payment request adds a key
                // (or a key is deleted) while this view is already on screen
                connectNostrIfConfigured()
            }
            .alertView(isPresented: $showAlert, currentAlert: currentAlert)
        }
        .task(id: visibleMints.map(\.mintID)) {
            await refreshSupportedPaymentMethods()
        }
        .environment(\.dismissToRoot, DismissToRootAction({ @MainActor in
            navigationDestination = nil
            navigationPath = NavigationPath()
        }))
    }

    @ViewBuilder
    private var depositDestination: some View {
        if let methods = supportedPaymentMethods {
            if methods.count == 1, let method = methods.first {
                DepositQuoteRequestView(paymentMethod: method)
            } else if methods.isEmpty {
                ContentUnavailableView("No supported payment methods",
                                       systemImage: "building.columns",
                                       description: Text("Add a mint that supports deposits to continue."))
                    .navigationTitle("Deposit")
            } else {
                PaymentMethodList(paymentDirection: .deposit, paymentMethods: methods)
            }
        } else {
            ProgressView("Loading payment methods…")
                .navigationTitle("Deposit")
        }
    }
    
    private func menuLabel(imageName: String,
                           text: String,
                           fade: Bool) -> some View {
        Text("\(Image(systemName: imageName))  \(text)")
            .opacity(fade ? 0.5 : 1)
            .font(.title3)
            .fontWeight(.semibold)
            .padding(EdgeInsets(top: 20, leading: 0, bottom: 20, trailing: 0))
            .frame(maxWidth: .infinity)
            .background(Color.secondary.opacity(0.3))
            .cornerRadius(buttonCornerRadius)
            .lineLimit(1)
            .overlay(
                RoundedRectangle(cornerRadius: buttonCornerRadius)
                    .stroke(
                        LinearGradient(
                            colors: [Color.gray.opacity(0.6), Color.gray.opacity(0.2)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            )
    }
    
    private func menuButtonLabel(title: String,
                                 subtitle: String,
                                 imageSystemName: String,
                                 fade: Bool) -> some View {
        Color.clear.overlay(
            HStack {
                VStack(alignment: .leading) {
                    Text(title)
                        .foregroundStyle(.white)
                        .font(.title3)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.gray)
                }
                Spacer()
                Image(systemName: imageSystemName)
            }
        )
        .opacity(fade ? 0.5 : 1)
        .padding(EdgeInsets(top: 24, leading: 12, bottom: 24, trailing: 12))
    }
    
    private func refreshSupportedPaymentMethods() async {
        supportedPaymentMethods = nil
        let mints = visibleMints
        var methods = [CashuSwift.Mint.Info.PaymentMethod]()
        var seen = Set<CashuSwift.PaymentMethodID>()

        for mint in mints {
            // Payment methods are assumed to be available in both directions.
            let options = await mint.supportedPaymentOptions(direction: .deposit)
            guard !Task.isCancelled else { return }

            for option in options where seen.insert(option.method).inserted {
                methods.append(.init(method: option.method,
                                     unit: option.unitCode,
                                     methodName: option.methodName,
                                     minAmount: option.minAmount,
                                     maxAmount: option.maxAmount,
                                     options: option.options,
                                     commands: option.commands))
            }
        }

        guard !Task.isCancelled, mints.map(\.mintID) == visibleMints.map(\.mintID) else { return }
        supportedPaymentMethods = methods
    }

    // MARK: - Nostr Ecash Receiving
    
    private var activeReceiveKeysExist: Bool {
        guard let wallet = wallets.first else { return false }
        return nostrKeys.contains { $0.wallet?.walletID == wallet.walletID && $0.isActive }
    }

    private func connectNostrIfConfigured() {
        guard activeReceiveKeysExist else {
            walletLogger.debug("No active nostr receive keys, skipping connection")
            return
        }

        if nostrService.hasRelayPool {
            // Already connected: make sure the subscription covers the current key set
            nostrService.refreshSubscriptions()
        } else {
            guard autoConnectEnabled else {
                walletLogger.debug("Auto-connect to relays disabled, skipping connection")
                return
            }
            walletLogger.info("Connecting to Nostr relays for ecash messages")
            nostrService.connect()
        }
    }

    private func processNewEcashMessages(_ messages: [ReceivedEcashMessage]) {
        // processedMessageIds only prevents duplicate concurrent tasks within this
        // session; the persisted NostrMessage ledger is the source of truth
        for message in messages where !processedMessageIds.contains(message.id) {
            processedMessageIds.insert(message.id)
            Task {
                await receiveEcashFromMessage(message)
            }
        }
    }

    private func ledgerEntry(for messageID: String) -> NostrMessage? {
        let descriptor = FetchDescriptor<NostrMessage>(predicate: #Predicate<NostrMessage> { $0.messageID == messageID })
        return try? modelContext.fetch(descriptor).first
    }

    /// Updates or inserts the persisted ledger row for a processed nostr message.
    private func recordOutcome(_ outcome: NostrMessage.Outcome,
                               for message: ReceivedEcashMessage,
                               eventID: UUID? = nil) {
        if let existing = ledgerEntry(for: message.id) {
            existing.outcome = outcome
            if let eventID { existing.eventID = eventID }
        } else {
            let receiverPubkeyHex = message.receiverPubkeyHex
            let keyDescriptor = FetchDescriptor<NostrKeypair>(predicate: #Predicate<NostrKeypair> { $0.publicKeyHex == receiverPubkeyHex })
            let keypair = try? modelContext.fetch(keyDescriptor).first
            modelContext.insert(NostrMessage(messageID: message.id,
                                             outcome: outcome,
                                             eventID: eventID,
                                             keypair: keypair))
        }
        do {
            try modelContext.save()
        } catch {
            walletLogger.error("Failed to save nostr message ledger entry: \(error)")
        }
    }
    
    private func receiveEcashFromMessage(_ message: ReceivedEcashMessage) async {
        guard let activeWallet else {
            walletLogger.error("No active wallet to receive ecash")
            return
        }

        // The persisted ledger is the cross-launch source of truth: skip anything
        // already redeemed or known to be spent without touching the network
        if let existing = ledgerEntry(for: message.id), existing.outcome.isTerminal {
            walletLogger.debug("Skipping message \(message.id), already processed (\(existing.outcome.rawValue))")
            return
        }

        let token = message.payload.toToken()

        // Get the mint URL from the token
        guard let mintURLString = token.proofsByMint.keys.first else {
            walletLogger.error("Could not determine mint URL from token")
            return
        }

        // Find the mint in our wallet
        guard let mint = activeWallet.mints.first(where: { $0.recognizes(mintURLString) && !$0.hidden }) else {
            walletLogger.warning("Received ecash from unknown mint: \(mintURLString)")
            // Retryable: if the user adds the mint later, a future replay redeems it.
            // Only alert the first time we see this message, not on every replay.
            let firstSighting = ledgerEntry(for: message.id) == nil
            recordOutcome(.unknownMint, for: message)
            if firstSighting {
                displayAlert(alert: AlertDetail(title: String(localized: "⚡ Incoming Ecash"),
                                                description: String(localized: "Received ecash from an unknown mint (\(mintURLString)). Add this mint to redeem.")))
            }
            return
        }

        // Check if proofs are still valid/unspent
        guard let proofs = token.proofsByMint[mintURLString] else {
            walletLogger.error("No proofs found in token")
            return
        }

        Task { @MainActor in
            let address = mint.url
            do {
                let session = try await NetworkController.shared.session(for: address)
                let proofStates = try await CashuSwift.check(proofs, mint: CashuSwift.Mint(url: address, keysets: mint.keysets), session: session)

                // All proofs must be unspent to proceed
                guard proofStates.allSatisfy({ $0 == .unspent }) else {
                    walletLogger.warning("Received ecash contains spent proofs, skipping")
                    recordOutcome(.spent, for: message)
                    return
                }

                walletLogger.info("Proofs are valid, receiving \(token.sum()) sats")

                // Get private key for P2PK locked tokens
                let privateKeyString = activeWallet.privateKeyData.map { String(bytes: $0) }

                let redeemResult = try await CashuSwift.receive(token: token,
                                                                of: CashuSwift.Mint(url: address, keysets: mint.keysets),
                                                                seed: activeWallet.seed,
                                                                privateKey: privateKeyString, session: session)

                walletLogger.debug("result of redeeming token DLEQ check; in: \(String(describing: redeemResult.inputDLEQ)) out: \(String(describing: redeemResult.outputDLEQ))")

                let internalProofs = try mint.addProofs(redeemResult.proofs, to: modelContext)

                let receiveEvent = Event.receiveEvent(unit: .sat,
                                                      shortDescription: "Receive",
                                                      wallet: activeWallet,
                                                      amount: redeemResult.proofs.sum,
                                                      longDescription: "",
                                                      proofs: internalProofs,
                                                      memo: token.memo,
                                                      mint: mint,
                                                      redeemed: true)
                receiveEvent.inputFee = token.sum() - redeemResult.proofs.sum
                modelContext.insert(receiveEvent)

                try modelContext.save()

                recordOutcome(.redeemed, for: message, eventID: receiveEvent.eventID)

            } catch {
                // Retryable: transient network or mint errors may resolve on a later replay
                let firstSighting = ledgerEntry(for: message.id) == nil
                recordOutcome(.failed, for: message)
                processedMessageIds.remove(message.id)
                if firstSighting {
                    displayAlert(alert: AlertDetail(title: String(localized: "Something went wrong"), description: String(localized: "An error occured while trying to redeem a token received via Nostr DMs. \(String(describing: error))")))
                }
                walletLogger.error("error while trying to auto-redeem token from nostr dm: \(error)")
            }
        }
    }

    private func displayAlert(alert: AlertDetail) {
        currentAlert = alert
        showAlert = true
    }
}

#if DEBUG
#Preview {
    WalletPreviewWrapper()
        .previewEnvironment()
}

private struct WalletPreviewWrapper: View {
    @State private var urlState: URLState?
    @State private var pendingNavigation: WalletView.Destination?

    var body: some View {
        WalletView(urlState: $urlState, pendingNavigation: $pendingNavigation)
    }
}
#endif
