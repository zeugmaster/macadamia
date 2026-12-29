import CashuSwift
import SwiftData
import SwiftUI
import OSLog

fileprivate let walletLogger = Logger(subsystem: "macadamia", category: "WalletView")

@MainActor
struct WalletView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @EnvironmentObject private var nostrService: NostrService
    @AppStorage("nostrAutoConnectEnabled") private var autoConnectEnabled: Bool = true
    
    @Query(filter: #Predicate<Wallet> { wallet in
        wallet.active == true
    }) private var wallets: [Wallet]

    @Query private var nostrKeys: [NostrKeypair]

    @State var showAlert: Bool = false
    @State var currentAlert: AlertDetail?
    @State private var supportedPaymentMethods: [CashuSwift.Mint.Info.PaymentMethod]?

    @Binding var urlState: URLState?
    @Binding var pendingNavigation: Destination?
    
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
            home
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
            .onReceive(nostrService.$inboxAlert.compactMap { $0 }) { alert in
                displayAlert(alert: alert)
            }
            .onChange(of: visibleMints.map(\.mintID)) { _, _ in
                // An added mint can unblock payments that arrived from it before
                nostrService.processInbox()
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
        .readableContentMargins()
        .task(id: visibleMints.map(\.mintID)) {
            await refreshSupportedPaymentMethods()
        }
        .environment(\.dismissToRoot, DismissToRootAction({ @MainActor in
            navigationDestination = nil
            navigationPath = NavigationPath()
        }))
    }

    /// The root's content follows the window width. The navigation modifiers stay outside of it,
    /// so resizing never rebuilds a pushed payment screen.
    private var home: some View {
        ZStack {
            if horizontalSizeClass == .regular {
                HStack(spacing: 0) {
                    VStack {
                        balanceCarousel
                            .padding(.top, 35) // lines the card up with the first history row
                        actionBar
                        Spacer()
                    }
                    .frame(maxWidth: 440)
                    EventList(style: .full)
                }
            } else {
                VStack {
                    Spacer(minLength: 40)
                    ZStack(alignment: .top) {
                        // Event list comes first to be visually behind the balance card
                        EventList(style: .minimal)
                            .padding(.horizontal, 40)
                            .safeAreaPadding(EdgeInsets(top: 180, leading: 0, bottom: 0, trailing: 0))
                        balanceCarousel
                    }
                    actionBar
                        .padding(.bottom, 20)
                }
            }
        }
        // The home lays itself out; only pushed screens use the stack's readable margins
        .contentMargins(.horizontal, nil, for: .scrollContent)
    }

    private var balanceCarousel: some View {
        BalanceCarousel()
            .onAppear {
                // quick sanity check for uniqueness of C across list of proofs
                guard let activeWallet else { return }
                let uniqueCs = Set(activeWallet.proofs.map( { $0.C }))
                if uniqueCs.count != activeWallet.proofs.count {
                    logger.critical("Wallet seems to contain duplicate proofs.")
                }
            }
    }

    private var actionBar: some View {
        WalletActionBar(destination: $navigationDestination) { error in
            displayAlert(alert: AlertDetail(with: error))
        }
        .padding(EdgeInsets(top: 20, leading: 16, bottom: 20, trailing: 16))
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
