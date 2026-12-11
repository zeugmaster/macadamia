//
//  DepositView.swift
//  macadamia
//
//  Created by zm on 15.09.26.
//

import SwiftUI
import SwiftData
import CashuSwift

/// A deposit quote and its persisted event, when available.
struct DepositQuote: Identifiable, Hashable {
    let id: UUID
    let response: any CashuSwift.MintQuoteResponse
    let mint: Mint
    let connectionURL: URL
    let option: PaymentOption
    let requestedAmount: Int?
    let lockingKeyCounter: UInt32?
    let pendingEvent: Event?

    init(response: any CashuSwift.MintQuoteResponse, mint: Mint, option: PaymentOption,
         requestedAmount: Int?, lockingKeyCounter: UInt32?, pendingEvent: Event? = nil) {
        self.id = pendingEvent?.eventID ?? UUID()
        self.response = response
        self.mint = mint
        self.connectionURL = pendingEvent?.connectionURLs?[mint.mintID.uuidString] ?? mint.url
        self.option = option
        self.requestedAmount = requestedAmount
        self.lockingKeyCounter = lockingKeyCounter
        self.pendingEvent = pendingEvent
    }

    var quoteID: String { response.quote }
    var request: String { response.request }
    var method: CashuSwift.PaymentMethodID { response.method }
    var paymentMethodKind: PaymentMethodKind { method.kind }
    var paymentMethodName: String { option.methodDisplayName }
    var unit: Unit { Unit(code: response.unit) }
    var amount: Int? { response.amount ?? requestedAmount }
    var expiry: Date? { response.expiry.map { Date(timeIntervalSince1970: TimeInterval($0)) } }

    /// The generic transport preserves method-specific fields such as accounting.
    var raw: CashuSwift.JSONObject? { (response as? CashuSwift.Generic.MintQuote)?.raw }
    var amountPaid: Int? { integerField("amount_paid") }
    var amountIssued: Int? { integerField("amount_issued") }

    /// BIP-21 link for wallets. The amount is a local hint only, so it is appended but never sent to the mint.
    var onchainPaymentURL: URL? {
        guard paymentMethodKind == .onchain else { return nil }
        var uri = "bitcoin:\(request)"
        if unit == .sat, let amount {
            uri += "?amount=\(Decimal(amount) / 100_000_000)"
        }
        return URL(string: uri)
    }

    private func integerField(_ name: String) -> Int? {
        guard case .integer(let value) = raw?[name] else { return nil }
        return Int(exactly: value)
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

struct DepositQuoteView: View {
    
    let quote: DepositQuote

    private var paymentMethodKind: PaymentMethodKind { quote.paymentMethodKind }

    @Environment(\.dismissToRoot) private var dismissToRoot
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    
    @AppStorage("amountlessOnchainWarningDismissed") private var amountlessOnchainWarningDismissed = false

    @State private var copied = false
    @State private var transactionSeen = false
    @State private var fetchedConfirmations: Int?
    @State private var hourglassStatus: HourglassProgressView.Status = .waiting
    @State private var statusText = String(localized: "Waiting for payment")
    @State private var pollingTimer: Timer?
    @State private var pollingTask: Task<Void, Never>?
    @State private var isIssuing = false
    
    @State private var showAlert = false
    @State private var currentAlert: AlertDetail?

    @MainActor private static var issuingQuoteIDs: Set<UUID> = []

    /// Resumed quotes carry a bare option, so the mint's threshold is fetched on demand.
    private var requiredConfirmations: Int? {
        quote.option.requiredConfirmations ?? fetchedConfirmations
    }

    private var showsTransaction: Bool {
        paymentMethodKind == .onchain && transactionSeen
    }

    private var statusRow: MintStatusRow {
        MintStatusRow(mint: quote.mint.displayName, text: statusText, status: hourglassStatus)
    }
        
    private var qrString: String? {
        switch paymentMethodKind {
        case .bolt11, .bolt12: quote.request
        case .onchain: quote.onchainPaymentURL?.absoluteString
        case .generic: quote.quoteID
        }
    }
    
    var body: some View {
        Group {
            if showsTransaction {
                // The cubes take over from the QR code; polling the mint continues underneath.
                OnchainTransaction(address: quote.request, requiredConfirmations: requiredConfirmations,
                                   settled: hourglassStatus == .success, quoteID: quote.quoteID, status: statusRow)
            } else {
                quoteList
            }
        }
        .animation(reduceMotion ? nil : .default, value: showsTransaction)
        .navigationTitle("\(quote.paymentMethodName) Deposit")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)    // we replace the system back button
        .toolbar {                              // with one that dismisses to root
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    withAnimation {
                        dismissToRoot()
                    }
                } label: {
                    Label("Done", systemImage: "chevron.backward")
                }
            }
        }
        .onAppear(perform: startPolling)
        .onDisappear {
            stopPolling()
            // Once issuance starts, let it finish saving any returned proofs.
            if !isIssuing { pollingTask?.cancel() }
        }
        .sensoryFeedback(.impact, trigger: transactionSeen)
        .sensoryFeedback(trigger: hourglassStatus) { _, status in
            switch status {
            case .waiting: nil
            case .success: .success
            case .failure: .error
            }
        }
        .task(id: hourglassStatus) {
            guard hourglassStatus == .success else { return }
            do {
                try await Task.sleep(for: .seconds(2))
                try Task.checkCancellation()
                withAnimation(reduceMotion ? nil : .default) {
                    dismissToRoot()
                }
            } catch {
                // Leaving the view cancels its pending dismissal.
            }
        }
        .task {
            guard paymentMethodKind == .onchain, requiredConfirmations == nil else { return }
            fetchedConfirmations = await quote.mint.supportedPaymentOptions(direction: .deposit)
                .first { $0.method == quote.method && $0.unit == quote.unit }?.requiredConfirmations
        }
        .alertView(isPresented: $showAlert, currentAlert: currentAlert)
    }
    
    private var quoteList: some View {
        List {
            Section {
                    if let amount = quote.amount {
                        HStack {
                            Text("Amount:")
                            Spacer()
                            Text(amountDisplayString(amount, unit: quote.unit))
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fontWeight(.semibold)
                        .listRowSeparator(.hidden)
                    }
                QRView(string: qrString)
                    .listRowInsets(EdgeInsets(top: quote.amount == nil ? 8 : 0,
                                              leading: 8,
                                              bottom: 8,
                                              trailing: 8))
            } header: {
                Text(quoteKindName)
            } footer: {
                HStack {
                    Text("Quote ID")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                    Spacer()
                    Text(quote.quoteID)
                        .lineLimit(1)
                        .font(.caption)
                        .monospaced()
                        .foregroundStyle(.secondary)
                        .truncationMode(.head)
                }
            }
            
            Section { statusRow }
            
            Section {
                // One row holding both buttons so they share the card background like PaymentMethodList.
                VStack(spacing: 0) {
                    Button {
                        if copied { return }
                        copyButtonPressed()
                        withAnimation {
                            copied = true
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            withAnimation {
                                copied = false
                            }
                        }
                    } label: {
                        Label("Copy \(quoteKindName)\(quote.paymentMethodKind == .generic ? " ID" : "")",
                              systemImage: copied ? "clipboard.fill" : "clipboard")
                            .frame(maxWidth: .infinity)
                            .padding()
                            .contentShape(.rect)
                    }
                    if paymentMethodKind == .onchain {
                        Divider()
                        Button {
                            if let url = quote.onchainPaymentURL { openURL(url) }
                        } label: {
                            Label("Open in Wallet", systemImage: "rectangle.portrait.and.arrow.forward")
                                .frame(maxWidth: .infinity)
                                .padding()
                                .contentShape(.rect)
                        }
                    }
                }
                .buttonStyle(.plain)
                .fontWeight(.medium)
                .lineLimit(1)
                // Drawn by the row itself: UIKit masks listRowBackground slightly inside the row on device, eating the hairline.
                // 26pt continuous is the inset-grouped section corner on iOS 26; anything squarer gets its corners masked on device.
                .background {
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .fill(.primary.opacity(0.08))
                        .strokeBorder(.primary.opacity(0.2), lineWidth: 0.5)
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
            .listSectionSpacing(16)
        }
    }
    
    private var quoteKindName: String {
        switch quote.paymentMethodKind {
        case .bolt11: "Invoice"
        case .bolt12: "Offer"
        case .onchain: "Address"
        case .generic: "Quote"
        }
    }
    
    // make sure to show the user an alert for amountless quotes
    private func copyButtonPressed() {
        if paymentMethodKind == .onchain && (!amountlessOnchainWarningDismissed) {
            let dismissButton = AlertButton(title: String(localized: "Got it"),
                                            role: .cancel,
                                            action: { })
            let dontShowAgainButton = AlertButton(title: String(localized: "Don't show again"),
                                                  role: .destructive) {
                amountlessOnchainWarningDismissed = true
            }
            var description = """
                Make sure to stay within this mint's limits when sending to the address.
                Onchain transactions outside of limits might not be honored by the mint, leading to a loss of funds.
                """
            if let min = quote.option.minAmount {
                description += "\n\n" + String(localized: "Minimum: \(amountDisplayString(min, unit: quote.unit))")
            }
            if let max = quote.option.maxAmount {
                description += "\n" + String(localized: "Maximum: \(amountDisplayString(max, unit: quote.unit))")
            }
            let alert = AlertDetail(title: "Warning",
                                    description: description,
                                    primaryButton: dismissButton,
                                    secondaryButton: dontShowAgainButton)
            displayAlert(alert: alert)
        }
        
        UIPasteboard.general.string = quote.request
    }
    
    @MainActor
    static func restoreQuote(from event: Event) throws -> DepositQuote {
        guard event.kind == .pendingMint else {
            throw CashuError.inputError("This transaction is not a pending deposit.")
        }
        guard let mint = event.mints?.first, let wallet = event.wallet, mint.wallet == wallet else {
            throw CashuError.inputError("The mint or wallet associated with this deposit is no longer available.")
        }

        let response: any CashuSwift.MintQuoteResponse
        let counter: UInt32?
        if let bolt11 = event.mintQuote {
            // Older events kept the amount on the event instead of inside the quote.
            response = CashuSwift.Bolt11.MintQuote(quote: bolt11.quote, request: bolt11.request,
                                                  amount: bolt11.amount ?? event.amount, unit: bolt11.unit,
                                                  state: bolt11.state, expiry: bolt11.expiry)
            counter = nil
        } else if let generic = event.genericMintQuote {
            response = generic
            counter = generic.nut20Counter
        } else {
            throw CashuError.inputError("The saved payment quote is missing or could not be read.")
        }
        guard !response.quote.isEmpty, !response.request.isEmpty, !response.unit.isEmpty else {
            throw CashuError.inputError("The saved deposit is missing its quote ID, payment request, or unit.")
        }

        let amount = event.amount.flatMap { $0 > 0 ? $0 : nil }
        return DepositQuote(response: response, mint: mint,
                            option: PaymentOption(mintID: mint.mintID, direction: .deposit,
                                                  unit: Unit(code: response.unit), method: response.method),
                            requestedAmount: amount, lockingKeyCounter: counter, pendingEvent: event)
    }

    @MainActor
    private func startPolling() {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" else { return }
        #endif
        guard hourglassStatus == .waiting, pollingTimer == nil, !isIssuing else { return }
        pollingTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            Task { @MainActor in
                checkPaymentState()
            }
        }
    }

    private func stopPolling() {
        pollingTimer?.invalidate()
        pollingTimer = nil
    }

    @MainActor
    private func checkPaymentState() {
        guard pollingTimer != nil, pollingTask == nil, hourglassStatus == .waiting else { return }

        pollingTask = Task { @MainActor in
            defer {
                pollingTask = nil
                isIssuing = false
            }
            do {
                if paymentMethodKind == .onchain, !transactionSeen,
                   await OnchainTransaction.explorerSawPayment(to: quote.request) {
                    transactionSeen = true
                    statusText = String(localized: "Transaction detected. Waiting for the mint")
                }
                let mint = CashuSwift.Mint(url: quote.connectionURL, keysets: quote.mint.keysets)
                let response: any CashuSwift.MintQuoteResponse
                if quote.method == .bolt11 {
                    response = try await CashuSwift.Bolt11.mintQuoteState(quote.quoteID, from: mint, session: try await NetworkController.shared.session(for: mint.url))
                } else {
                    response = try await CashuSwift.Generic.mintQuoteState(quote.quoteID,
                                                                          method: quote.method,
                                                                          from: mint, session: try await NetworkController.shared.session(for: mint.url))
                }
                try Task.checkCancellation()
                guard response.quote == quote.quoteID, response.unit == quote.response.unit,
                      response.method == quote.method else {
                    throw CashuError.inputError("The mint returned payment status for a different quote.")
                }
                guard let amount = try Self.amountToIssue(for: response, requestedAmount: quote.amount) else {
                    return
                }

                stopPolling()
                isIssuing = true
//                statusText = String(localized: "Payment received. Issuing ecash...")
                try await Self.issueEcash(for: quote, amount: amount, in: modelContext)
                statusText = String(localized: "Ecash received!")
                hourglassStatus = .success
            } catch {
                guard !Task.isCancelled else { return }
                stopPolling()
                let detail = Self.errorDescription(error)
                statusText = isIssuing
                    ? String(localized: "Could not issue ecash. \(detail)")
                    : String(localized: "Could not check payment. \(detail)")
                hourglassStatus = .failure
                logger.error("Deposit failed: \(error)")
            }
        }
    }

    /// Accounting-based methods can receive multiple payments, including amountless deposits.
    static func amountToIssue(for response: any CashuSwift.MintQuoteResponse,
                              requestedAmount: Int?) throws -> Int? {
        // An on-chain amount is only a hint for the payment link; never issue against it.
        let requestedAmount = response.method.kind == .onchain ? nil : requestedAmount
        let generic = response as? CashuSwift.Generic.MintQuote
        let state: String?
        if case .string(let rawState) = generic?.raw["state"] {
            state = rawState.uppercased()
        } else {
            state = response.state?.rawValue
        }

        switch state {
        case "ISSUED": throw CashuError.proofsAlreadyIssuedForQuote
        case "EXPIRED": throw CashuError.quoteIsExpired
        case "FAILED": throw CashuError.inputError("The mint reported that this deposit failed.")
        default: break
        }

        if let raw = generic?.raw, raw["amount_paid"] != nil || raw["amount_issued"] != nil {
            guard case .integer(let paid) = raw["amount_paid"],
                  case .integer(let issued) = raw["amount_issued"] ?? .integer(0),
                  issued >= 0, paid >= issued,
                  let available = Int(exactly: paid - issued) else {
                throw CashuError.invalidQuoteAccounting
            }
            if available > 0 { return available }
        } else if state == "PAID" {
            guard let amount = response.amount ?? requestedAmount, amount > 0 else {
                throw CashuError.inputError("The mint marked the quote as paid without an amount to issue.")
            }
            return amount
        }

        // Paid funds remain claimable even after the payment request has expired.
        if state != "PENDING", let expiry = response.expiry,
           Date(timeIntervalSince1970: TimeInterval(expiry)) <= Date() {
            throw CashuError.quoteIsExpired
        }
        return nil
    }

    @MainActor
    static func issueEcash(for quote: DepositQuote, amount: Int, in context: ModelContext, network: NetworkController = .shared) async throws {
        guard let wallet = quote.mint.wallet else {
            throw CashuError.inputError("The wallet associated with this deposit is no longer available.")
        }
        if let pendingEvent = quote.pendingEvent, !pendingEvent.visible {
            throw CashuError.proofsAlreadyIssuedForQuote
        }
        // A pending event can be reopened while a previous view finishes issuing it.
        guard issuingQuoteIDs.insert(quote.id).inserted else {
            throw CashuError.inputError("This deposit is already being issued. Wait for it to finish.")
        }
        defer { issuingQuoteIDs.remove(quote.id) }
        let mint = CashuSwift.Mint(url: quote.connectionURL, keysets: quote.mint.keysets)
        let result: CashuSwift.IssueResult
        let event: Event

        switch quote.response {
        case let bolt11 as CashuSwift.Bolt11.MintQuote:
            result = try await CashuSwift.Bolt11.mint(quote: bolt11, from: mint, seed: wallet.seed, session: try await network.session(for: mint.url))
            event = Event.mintEvent(unit: quote.unit, shortDescription: "Ecash created", wallet: wallet,
                                    quote: bolt11, mint: quote.mint, amount: result.proofs.sum)
        case var generic as CashuSwift.Generic.MintQuote:
            if let pubkey = generic.lockingPubkey {
                guard let counter = quote.lockingKeyCounter else {
                    throw CashuError.inputError("The signing-key counter for this locked deposit is missing.")
                }
                let key = try CashuSwift.Generic.quoteLockingKey(seed: wallet.seed, counter: counter)
                guard key.publicKey.lowercased() == pubkey.lowercased() else {
                    throw CashuError.invalidKey("The deposit's signing key does not match this wallet.")
                }
                generic = generic.addingNut20Counter(counter)
                result = try await CashuSwift.Generic.mint(quote: generic, from: mint, seed: wallet.seed,
                                                          quoteKey: key.privateKey, amount: amount,
                                                          signatureFormat: .legacyConcat, session: try await network.session(for: mint.url)) // Compatibility with CDK <= rev 6132607.
            } else {
                guard quote.lockingKeyCounter == nil else {
                    throw CashuError.invalidKey("The locked deposit is missing its public key.")
                }
                result = try await CashuSwift.Generic.mint(quote: generic, from: mint,
                                                          amount: amount, seed: wallet.seed, session: try await network.session(for: mint.url))
            }
            event = Event.mintEvent(unit: quote.unit, shortDescription: "Ecash created", wallet: wallet,
                                    genericQuote: generic, mint: quote.mint, amount: result.proofs.sum)
        default:
            throw CashuError.unsupportedPaymentMethod("This deposit's quote format cannot be issued.")
        }

        // Do not check cancellation between receiving proofs and persisting them.
        do {
            try quote.mint.addProofs(result.proofs, to: context)
            context.insert(event)
            quote.pendingEvent?.visible = false
            try context.save()
        } catch {
            quote.pendingEvent?.visible = true
            throw macadamiaError.databaseError("Ecash was issued, but could not be saved to the wallet. \(error.localizedDescription)")
        }
        logger.info("DLEQ check on deposit issuance: \(String(describing: result.dleqResult))")
    }

    private static func errorDescription(_ error: Error) -> String {
        switch error {
        case CashuError.networkError:
            String(localized: "The mint could not be reached. Check your internet connection.")
        case CashuError.quoteIsExpired:
            String(localized: "This payment request has expired. Create a new deposit to continue.")
        case CashuError.proofsAlreadyIssuedForQuote:
            String(localized: "The mint reports that ecash has already been issued for this quote.")
        case CashuError.invalidQuoteAccounting:
            String(localized: "The mint returned inconsistent paid and issued amounts. The deposit could not be redeemed.")
        case macadamiaError.databaseError(let message):
            message
        default:
            error.localizedDescription
        }
    }
    
    private func displayAlert(alert: AlertDetail) {
        currentAlert = alert
        showAlert = true
    }
}

/// Mint name and payment status with the hourglass: the row every payment flow shows while it waits on the mint.
struct MintStatusRow: View {
    let mint: String
    let text: String
    let status: HourglassProgressView.Status

    private var color: Color {
        switch status {
        case .waiting: .primary
        case .success: .successGreen
        case .failure: .failureRed
        }
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text("Mint".uppercased())
                Spacer()
                Text(mint)
            }
            HStack {
                Text("Status".uppercased())
                Spacer()
                Text(text)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .fontWeight(.regular)
                HourglassProgressView(status: status)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(color)
            .animation(.easeInOut(duration: 0.25), value: status)
        }
        .listRowBackground(EmptyView())
        .font(.caption)
        .fontWeight(.medium)
    }
}

struct HourglassProgressView: View {
    enum Status: Equatable {
        case waiting, success, failure
    }

    let status: Status

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rotation = 0.0

    private var shouldRotate: Bool {
        switch (status, scenePhase, reduceMotion) {
        case (.waiting, .active, false): true
        default: false
        }
    }

    private var symbol: String {
        switch status {
        case .waiting: "hourglass.bottomhalf.filled"
        case .success: "checkmark"
        case .failure: "xmark"
        }
    }

    var body: some View {
        Image(systemName: symbol)
            .contentTransition(reduceMotion ? .identity : .symbolEffect)
            .animation(shouldRotate ? .easeInOut(duration: 0.5) : nil) { content in
                content.rotationEffect(.degrees(shouldRotate ? rotation : 0))
            }
            .task(id: shouldRotate) {
                var reset = Transaction(animation: nil)
                reset.disablesAnimations = true
                withTransaction(reset) {
                    rotation = 0
                }
                guard shouldRotate else { return }
                do {
                    while !Task.isCancelled {
                        try await Task.sleep(for: .seconds(2))
                        try Task.checkCancellation()
                        rotation += 360
                    }
                } catch {

                }
            }
    }
}

#if DEBUG
#Preview("BOLT11") {
    NavigationStack {
        DepositQuoteView(quote: DepositQuotePreview.bolt11)
    }
    .previewEnvironment()
}

#Preview("BOLT12 · Amountless") {
    NavigationStack {
        DepositQuoteView(quote: DepositQuotePreview.bolt12)
    }
    .previewEnvironment()
}

#Preview("On-chain") {
    NavigationStack {
        DepositQuoteView(quote: DepositQuotePreview.onchain)
    }
    .previewEnvironment()
}

#Preview("Generic") {
    NavigationStack {
        DepositQuoteView(quote: DepositQuotePreview.generic)
    }
    .previewEnvironment()
}
#endif
