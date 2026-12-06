import SwiftUI
import SwiftData
import CashuSwift
import OSLog

fileprivate var redeemLogger = Logger(subsystem: "macadamia", category: "redeem")

struct RedeemView<AdditionalControls: View>: View {
        
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    #if !APP_EXTENSION
    @Environment(\.dismissToRoot) private var dismissToRoot
    #endif
    
    @Query(filter: #Predicate<AppSchemaV1.Wallet> { wallet in
        wallet.active == true
    }) private var wallets: [AppSchemaV1.Wallet]
    var activeWallet: AppSchemaV1.Wallet? {
        wallets.first
    }
    
    private let tokenString: String
    private let autoRedeem: Bool
    private let additionalControls: AdditionalControls?
    private let onSuccess: (() -> Void)?
    
    private let token: CashuSwift.Token?
    
    @State private var buttonState: ActionButtonState = .idle("")
    
    private enum Selection { case add, swap }
    @State private var selection: Selection?
    @State private var swapTargetMint: Mint?
    
    @State private var didAddLockedToken = false
    @State private var didStartAutoRedeem = false
    
    @State private var showAlert: Bool = false
    @State private var currentAlert: AlertDetail?
    
    var hideButtonShadow: Bool {
    #if APP_EXTENSION
        true
    #else
        false
    #endif
    }

    
    /// - Parameter autoRedeem: Starts redeeming as soon as the view appears when
    ///   the token's mint is known and the token is either unlocked or locked to
    ///   this wallet's key. Unknown mints and foreign locks still wait for the
    ///   user, so adding a mint or swapping stays an explicit decision.
    init(tokenString: String,
         autoRedeem: Bool = false,
         @ViewBuilder additionalControls: () -> AdditionalControls? = { EmptyView() },
         onSuccess: (() -> Void)? = nil) {
        self.tokenString = tokenString
        self.autoRedeem = autoRedeem
        self.token = try? tokenString.deserializeToken()
        self.additionalControls = additionalControls()
        self.onSuccess = onSuccess
    }
    
    var body: some View {
        ZStack {
            List {
                Section {
                    if let token {
                        TokenText(text: tokenString)
                            .frame(idealHeight: 60)
                        HStack {
                            Text("Total Amount: ")
                            Spacer()
                            AmountView(amount: token.sum(), unit: Unit(token.unit) ?? .sat)
                        }
                        .foregroundStyle(.secondary)
                        if let tokenMemo = token.memo, !tokenMemo.isEmpty {
                            Text("Memo: \(tokenMemo)")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Unable to decode token.")
                    }
                } header: {
                    Text("cashu Token")
                }
                if let additionalControls {
                    Section {
                        additionalControls
                    }
                }
                
                if let tokenLockState {
                    if let knownMintFromToken {
                        Section {
                            Text(knownMintFromToken.displayName)
                                .onAppear {
                                    buttonState = .idle(String(localized: "Redeem"), action: { redeem() })
                                    if autoRedeem && !didStartAutoRedeem && canRedeemWithoutInteraction {
                                        didStartAutoRedeem = true
                                        redeem()
                                    }
                                }
                                .foregroundStyle(.secondary)
                        } header: {
                            Text("Mint")
                        }
                        switch tokenLockState {
                        case .match, .mismatch, .noKey, .partial:
                            LockedTokenBanner(dleqState: dleqResult, lockState: tokenLockState) {
                                Button {
                                    redeemLater()
                                } label: {
                                    Spacer()
                                    if didAddLockedToken {
                                        Image(systemName: "checkmark")
                                        Text(String(localized: "Added"))
                                    } else {
                                        Image(systemName: "hourglass")
                                        Text(String(localized: "Redeem Later"))
                                    }
                                    Spacer()
                                }
                                .padding(2)
                            }
                            .listRowBackground(EmptyView())
                        case .notLocked:
                            EmptyView()
                        }
                    } else {
                        switch tokenLockState {
                        case .match, .mismatch, .noKey, .partial:
                            selector(hideSwapOption: true)
                            LockedTokenBanner(dleqState: dleqResult, lockState: tokenLockState) {
                                EmptyView()
                            }
                            .listRowBackground(EmptyView())
                        case .notLocked:
                            #if APP_EXTENSION
                            selector(hideSwapOption: true)
                                .onAppear {
                                    buttonState = .idle(String(localized: "Select"))
                                }
                            #else
                            // Swap is sat-only for now — non-sat tokens
                            // can still be redeemed by adding the mint.
                            selector(hideSwapOption: !tokenIsSat)
                                .onAppear {
                                    buttonState = .idle(String(localized: "Select"))
                                }
                            #endif
                        }
                    }
                } else {
                    Text("Error while determining token lock state.")
                }
                Spacer(minLength: 50)
                    .listRowBackground(Color.clear)
            }
            .alertView(isPresented: $showAlert, currentAlert: currentAlert)
            VStack {
                Spacer()
                ActionButton(state: $buttonState, hideShadow: hideButtonShadow)
                    .actionDisabled(knownMintFromToken == nil && selection == nil)
            }
        }
    }
    
    private func selector(hideSwapOption: Bool = false) -> some View {
        Group {
            if let token {
                Section {
                    HStack {
                        Image(systemName: selection == .add ? "checkmark.circle.fill" : "circle")
                            .foregroundColor(selection == .add ? .accentColor : .secondary)
                        Text("Add Mint ")
                        Spacer()
                        if let mintURLString = token.proofsByMint.first?.key {
                            Text(mintURLString.strippingHTTPPrefix())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        selection = .add
                        
                        if let mintURLString = token.proofsByMint.first?.key {
                            buttonState = .idle(String(localized: "Add & Redeem"), action: {
                                addAndRedeem(mintURLstring: mintURLString)
                            })
                        }
                    }
                    .onAppear {
                        if hideSwapOption {
                            selection = .add
                            
                            if let mintURLString = token.proofsByMint.first?.key {
                                buttonState = .idle(String(localized: "Add & Redeem"), action: {
                                    addAndRedeem(mintURLstring: mintURLString)
                                })
                            }
                        }
                    }
                } header: {
                    Text("Unknown Mint")
                } footer: {
                    Text("If you trust this mint selecting this option will add it to the list of known mints and redeem the token.")
                }

                if !hideSwapOption {
                    Section {
                        HStack {
                            Image(systemName: selection == .swap ? "checkmark.circle.fill" : "circle")
                                .foregroundColor(selection == .swap ? .accentColor : .secondary)
                            MintPicker(label: String(localized: "Transfer to"),
                                       selectedMint: $swapTargetMint,
                                       allowsNoneState: false)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            selection = .swap
                            
                            if let swapTargetMint {
                                buttonState = .idle(String(localized: "Transfer"), action: { swap(to: swapTargetMint) })
                            }
                        }
                        .disabled(swapMintsEmpty)
                        .opacity(swapMintsEmpty ? 0.6 : 1.0)
                    } footer: {
                        Text("If you do not trust the mint of this token, you can swap its value to one of your trusted mints via Lightning (will incur fees).")
                    }
                }
            } else {
                EmptyView()
            }
        }
        .listStyle(InsetGroupedListStyle())
        .disabled(buttonState.type == .loading)
    }
    
    private var swapMintsEmpty: Bool {
        activeWallet?.mints.filter(not: \.hidden).isEmpty ?? true
    }

    /// Swap currently melts-then-mints through Lightning and is sat-only
    /// in its current shape. We surface the swap option only for sat
    /// tokens until the multi-unit swap story is in place.
    private var tokenIsSat: Bool {
        guard let token else { return false }
        return Unit(code: token.unit) == .sat
    }
    
    // MARK: - ADD
    
    private func addAndRedeem(mintURLstring: String) {
        guard let wallet = activeWallet, let url = URL(string: mintURLstring) else {
            return
        }
        if AlertDetail.asksBeforeAdding(url) {
            displayAlert(alert: AlertDetail(torMint: { addAndRedeem(mintURLstring: mintURLstring) }))
            return
        }

        buttonState = .loading()

        Task {
            do {
                switch try await MintConnections.prepare(url: url, wallet: wallet, in: modelContext) {
                case .ready:
                    #if !APP_EXTENSION
                    MintListBackup.publishCurrentList(for: wallet)
                    #endif
                    redeem()
                case .change(let change):
                    buttonState = .idle(String(localized: "Add and Redeem"), action: { addAndRedeem(mintURLstring: mintURLstring) })
                    // Either choice remembers the token's address, so the token becomes redeemable.
                    @MainActor func apply(useNewAddress: Bool) {
                        do {
                            try change.apply(in: modelContext, useNewAddress: useNewAddress)
                            #if !APP_EXTENSION
                            MintListBackup.publishCurrentList(for: wallet)
                            #endif
                            redeem()
                        } catch { displayAlert(alert: AlertDetail(with: error)) }
                    }
                    displayAlert(alert: AlertDetail(change: change, use: { apply(useNewAddress: true) },
                                                    keep: { apply(useNewAddress: false) }))
                }

            } catch {
                buttonState = .fail()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    buttonState = .idle(String(localized: "Add and Redeem"), action: redeem)
                }
                redeemLogger.error("could not add mint \(mintURLstring) due to error \(error)")
                displayAlert(alert: AlertDetail(with: error))
            }
        }
    }
    
    // MARK: - REDEEM
    
    @MainActor
    private func redeem() {
        
        guard let activeWallet else {
            redeemLogger.error("""
                         "could not redeem, one or more of the following variables are nil:
                         activeWallet: \(activeWallet.debugDescription)
                         """)
            let alertDetail: AlertDetail
            #if APP_EXTENSION
            alertDetail = AlertDetail(title: "Set Up Wallet",
                                      description: "If you are using macadamia for the first time, please complete the onboarding in the main app.",
                                      primaryButton: AlertButton(title: String(localized: "Open macadamia"),
                                                                 action: {
                                                                     if let url = URL(string: "cashu:") {
                                                                         openURL(url)
                                                                     }
                                                                 }))
            #else
            alertDetail = AlertDetail(title: "Wallet not initialized.", description: "No active wallet could be found for this operation. Aborting.")
            #endif
            displayAlert(alert: alertDetail)
            return
        }
        
        guard let token else {
            return
        }

        let tokenUnit = Unit(code: token.unit)

        // make sure the mint is known AND NOT HIDDEN
        guard let mint = activeWallet.mints.first(where: {
                $0.recognizes(token.proofsByMint.keys.first) &&
                $0.hidden == false}) else {
            redeemLogger.error("unable to determinw mint to redeem from.")
            return
        }
        
        buttonState = .loading()
        
        let keyString = activeWallet.privateKeyData.map { String(bytes: $0) }
        
        Task {
            do {
                let receiveResult = try await CashuSwift.receive(token: token,
                                                                 of: CashuSwift.Mint(mint),
                                                                 seed: activeWallet.seed,
                                                                 privateKey: keyString, session: try await NetworkController.shared.session(for: mint.url)) // if the token is not locked the key is ignored
                redeemLogger.info("""
                                  DLEQ verification for input: \(String(describing: receiveResult.inputDLEQ)), 
                                  output: \(String(describing: receiveResult.outputDLEQ))
                                  """)
                
                let proofs = try mint.addProofs(receiveResult.proofs, to: modelContext)
                
                let event = Event.receiveEvent(unit: tokenUnit,
                                               shortDescription: "Receive",
                                               wallet: activeWallet,
                                               amount: proofs.sum,
                                               longDescription: "",
                                               proofs: proofs,
                                               memo: token.memo ?? "",
                                               mint: mint,
                                               redeemed: true)
                event.inputFee = token.sum() - proofs.sum
                
                modelContext.insert(event)
                try modelContext.save()
                
                buttonState = .success()
                
                if let onSuccess {
                    onSuccess()
                }
                
                leaveAfterSuccess(delay: 1.5)
            } catch {
                redeemLogger.error("error during redeeming of token \(error)")
                displayAlert(alert: AlertDetail(with: error))
                buttonState = .fail()
            }
        }
    }
    
    // MARK: - SWAP
    
    private func swap(to mint: Mint) {
        guard let token else {
            return
        }
        
        buttonState = .loading()
        
        let swapManager = InlineSwapManager(modelContext: modelContext) { state in
            switch state {
            case .ready:
                break
            case .loading:
                buttonState = .loading(String(localized: "Preparing..."))
            case .melting:
                buttonState = .loading(String(localized: "Paying..."))
            case .minting:
                buttonState = .loading(String(localized: "Issuing..."))
            case .success:
                buttonState = .success()
                leaveAfterSuccess(delay: 1.5)
                if let onSuccess {
                    onSuccess()
                }
            case .pending(let message):
                buttonState = .idle(String(localized: "Close"), action: { dismiss() })
                displayAlert(alert: AlertDetail(title: String(localized: "Transfer Pending"),
                                                description: message))
            case .fail(let error):
                buttonState = .fail()
                redeemLogger.error("could not swap token to mint due to error \(error)")
                if let error {
                    displayAlert(alert: AlertDetail(with: error))
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    buttonState = .idle(String(localized: "Transfer"), action: { swap(to: mint) })
                }
            }
        }
        
        if let seed = activeWallet?.seed {
            swapManager.swap(token: token, toMint: mint, seed: seed)
        } else {
            displayAlert(alert: AlertDetail(title: String(localized: "This wallet does not appear to have a seed.")))
        }
    }
    
    // MARK: - REDEEM LATER
    
    private func redeemLater() {
        guard let activeWallet, let knownMintFromToken, let token else {
            return
        }
        
        guard tokenLockState == .match else {
            return
            // show error
        }
        
        let event = Event.pendingReceiveEvent(unit: Unit(token.unit) ?? .sat,
                                              shortDescription: "Pending Receive",
                                              wallet: activeWallet,
                                              amount: token.sum(),
                                              token: token,
                                              memo: token.memo,
                                              mint: knownMintFromToken)
        
        modelContext.insert(event)
        try? modelContext.save()
        
        withAnimation {
            didAddLockedToken = true
        }
        
        leaveAfterSuccess(delay: 1)
        
        if let onSuccess {
            onSuccess()
        }
    }
    
    // MARK: - MISC
    
    /// Once the token is dealt with, the whole flow is finished: after the
    /// success state has been visible for `delay`, return to the wallet root
    /// like the other flows do, no matter how deep this screen was pushed
    /// (e.g. from the payment request screen after an NFC payment). The
    /// Messages extension has no navigation stack and dismisses via `onSuccess`.
    private func leaveAfterSuccess(delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            #if APP_EXTENSION
            dismiss()
            #else
            dismissToRoot()
            #endif
        }
    }
    
    /// True when redeeming can succeed without the user resolving anything first.
    private var canRedeemWithoutInteraction: Bool {
        switch tokenLockState {
        case .notLocked, .match:
            return true
        case .mismatch, .noKey, .partial, nil:
            return false
        }
    }
    
    private var knownMintFromToken: Mint? {
        let mintURLString = token?.proofsByMint.first?.key
        if let activeWallet {
            return activeWallet.mints.first(where: { $0.recognizes(mintURLString) &&
                                                     $0.hidden == false })
        } else {
            return nil
        }
    }
    
    private var dleqResult: CashuSwift.Crypto.DLEQVerificationResult {
        if let knownMintFromToken, let token, let proofs = token.proofsByMint.first?.value {
            do {
                return try CashuSwift.Crypto.checkDLEQ(for: proofs, with: knownMintFromToken)
            } catch {
                redeemLogger.error("DLEQ verification failed with error \(error)")
                return .fail
            }
        } else {
            return .noData
        }
    }
    
    private var tokenLockState: CashuSwift.Token.LockVerificationResult? {
        try? token?.checkAllInputsLocked(to: activeWallet?.publicKeyString)
    }
    
    private func displayAlert(alert: AlertDetail) {
        currentAlert = alert
        showAlert = true
    }
}

extension String {
    func strippingHTTPPrefix() -> String {
        let lower = self.lowercased()
        if lower.hasPrefix("https://") {
            return String(self.dropFirst(8))
        } else if lower.hasPrefix("http://") {
            return String(self.dropFirst(7))
        }
        return self
    }
}

extension Optional where Wrapped == String {
    func strippingHTTPPrefix() -> String? {
        guard let url = self else { return nil }
        return url.strippingHTTPPrefix()
    }
}

extension Sequence {
    func filter(not keyPath: KeyPath<Element, Bool>) -> [Element] {
        filter { !$0[keyPath: keyPath] }
    }
}
