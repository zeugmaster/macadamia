//
//  EventSummary.swift
//  macadamia
//
//  Created by zm on 24.08.25.
//

import SwiftUI
import CashuSwift
import SwiftData

struct MintEventSummary: View {
    let event: Event
    @State private var showDetails = false
    
    var body: some View {
        List {
            Section {
                HStack {
                    Text("Issued at: ")
                    Spacer()
                    Text(event.date.formatted())
                }
                HStack {
                    Text("Amount: ")
                    Spacer()
                    AmountView(amount: event.amount ?? 0, unit: event.currencyUnit, showUnit: false)
                }
                HStack {
                    Text("Unit: ")
                    Spacer()
                    Text(event.currencyUnit.currencyCode)
                }
                if let text = event.mintQuote?.request {
                    CopyableRow(label: "Bolt11 Invoice", value: text)
                        .foregroundStyle(.secondary)
                } else if let genericQuote = event.genericMintQuote {
                    CopyableRow(label: String(localized: "Payment Request"), value: genericQuote.request)
                        .foregroundStyle(.secondary)
                    if genericQuote.method.kind == .onchain {
                        NavigationLink {
                            OnchainTransaction(address: genericQuote.request, settled: true, quoteID: genericQuote.quote)
                                .navigationTitle("Transaction")
                                .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            Label("View Transaction", systemImage: "cube")
                        }
                    }
                }
            }
            
            Section {
                Button {
                    withAnimation {
                        showDetails.toggle()
                    }
                } label: {
                    HStack {
                        if showDetails {
                            Text("Hide details")
                        } else {
                            Text("Show details")
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundColor(.secondary)
                            .font(.footnote)
                            .rotationEffect(.degrees(showDetails ? 90 : 0))
                    }
                    .opacity(0.8)
                }
                
                if showDetails {
                    CopyableRow(label: "Quote ID", value: event.mintQuote?.quote ?? event.genericMintQuote?.quote ?? "nil")
                }
            }
        }
    }
}

struct MeltEventSummary: View {
    let events: [Event]
    
    @State private var showDetails = false
    
    var totalAmount: Int {
        events.compactMap { $0.amount }.reduce(0, +)
    }

    // nil when no part carries the field (rows from before it existed)
    var totalInputFee: Int? {
        let fees = events.compactMap(\.inputFee)
        return fees.isEmpty ? nil : fees.reduce(0, +)
    }

    var totalPaymentFee: Int? {
        let fees = events.compactMap(\.paymentFee)
        return fees.isEmpty ? nil : fees.reduce(0, +)
    }
    
    var isMultiPath: Bool {
        events.count > 1
    }

    private var onchainQuote: CashuSwift.Onchain.MeltQuote? {
        events.first?.onchainMeltQuote
    }
    
    var body: some View {
        List {
            Section("Payment Summary") {
                HStack {
                    Text("Payment Date")
                    Spacer()
                    Text(events.first?.date.formatted() ?? "")
                }
                
                HStack {
                    Text("Total Amount")
                    Spacer()
                    AmountView(amount: totalAmount, unit: events.first?.currencyUnit ?? .sat)
                }

                if let totalInputFee {
                    HStack {
                        Text("Input Fee")
                        Spacer()
                        AmountView(amount: totalInputFee, unit: events.first?.currencyUnit ?? .sat)
                    }
                    .foregroundStyle(.secondary)
                }

                if let totalPaymentFee {
                    HStack {
                        if events.first?.lightningMeltQuote != nil {
                            Text("Lightning Fee")
                        } else if onchainQuote != nil {
                            Text("Mining Fee")
                        } else {
                            Text("Payment Fee")
                        }
                        Spacer()
                        AmountView(amount: totalPaymentFee, unit: events.first?.currencyUnit ?? .sat)
                    }
                    .foregroundStyle(.secondary)
                }
                
                HStack {
                    Text("Payment Type")
                    Spacer()
                    HStack(spacing: 4) {
                        if isMultiPath {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.caption)
                        }
                        Text(isMultiPath ? "Multi-Path Payment" : "Single Payment")
                    }
                    .foregroundStyle(.secondary)
                }
                
                if isMultiPath {
                    HStack {
                        Text("Payment Parts")
                        Spacer()
                        Text("\(events.count)")
                            .foregroundStyle(.secondary)
                    }
                }

                if let onchainQuote {
                    NavigationLink {
                        OnchainTransaction(address: onchainQuote.request, settled: true, quoteID: onchainQuote.quote,
                                           txid: onchainQuote.transactionID)
                            .navigationTitle("Transaction")
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        Label("View Transaction", systemImage: "cube")
                    }
                }
            }
            
            Section {
                ForEach(events) { event in
                    HStack {
                        Text(event.mints?.first?.displayName ?? "nil")
                        Spacer()
                        AmountView(amount: event.amount ?? 0, unit: event.currencyUnit)
                            .monospaced()
                    }
                    .lineLimit(1)
                }
            } header: {
                HStack {
                    Text("Mint")
                    Spacer()
                    Text("Amount")
                }
            }
            
            Section {
                Button {
                    withAnimation {
                        showDetails.toggle()
                    }
                } label: {
                    HStack {
                        if showDetails {
                            Text("Hide details")
                        } else {
                            Text("Show details")
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundColor(.secondary)
                            .font(.footnote)
                            .rotationEffect(.degrees(showDetails ? 90 : 0))
                    }
                    .opacity(0.8)
                }
                
                if showDetails {
                    ForEach(events) { event in
                        CopyableRow(label: (event.mints?.first?.displayName ?? "nil") + " - Quote ID",
                                    value: event.bolt11MeltQuote?.quote ?? event.genericMeltQuote?.quote ?? "nil")
                    }
                    if let quote = events.first?.lightningMeltQuote, quote.method == .bolt12,
                       let offer = quote.request {
                        CopyableRow(label: "Offer", value: offer)
                    }
                    CopyableRow(label: "Preimage", value: events.first?.preImage ?? "nil")
                }
            }
        }
        .navigationTitle(isMultiPath ? "Multi-Path Payment" : "Payment")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct SendEventView: View {
    var event: Event
    
    @Environment(\.modelContext) private var modelContext
    @State private var recovering = false
    @State private var recoveryError: String?
    @State private var tokenState: TokenState = .unknown
    
    enum TokenState {
        case unknown
        case spent
        case pending
    }
    
    var token: CashuSwift.Token? {
        guard event.sendContextData == nil else { return nil }
        if let token = event.token { return token }
        
        if let proofs = event.proofs,
           !proofs.isEmpty,
           let mints = event.mints,
           mints.count == 1 {
            
            // NUT-01 mandates lowercase unit codes on the wire. Our
            // `currencyCode` returns uppercase for fiat (for display), so
            // lowercase it here when feeding the token wire format.
            return CashuSwift.Token(proofs: [mints.first!.publicURL.absoluteString: proofs],
                                    unit: event.currencyUnit.currencyCode.lowercased(),
                                    memo: event.memo)
        }
        return nil
    }
    
    var body: some View {
        List {
            Section {
                HStack {
                    Text("Created at: ")
                    Spacer()
                    Text(event.date.formatted())
                }
                if let mint = event.mints?.first {
                    HStack {
                        Text("Mint: ")
                        Spacer()
                        Text(mint.displayName)
                    }
                }
                if let memo = event.memo, !memo.isEmpty {
                    HStack {
                        Text("Memo: ")
                        Spacer()
                        Text(memo)
                    }
                }
                if let fee = event.inputFee {
                    HStack {
                        Text("Swap Fee: ")
                        Spacer()
                        AmountView(amount: fee, unit: event.currencyUnit)
                    }
                    .foregroundStyle(.secondary)
                }
                if event.sendContextData != nil {
                    Text("This send is awaiting confirmation. Its funds remain reserved.")
                        .foregroundStyle(.secondary)
                    Button("Recover send") {
                        Task {
                            recovering = true
                            defer { recovering = false }
                            do {
                                _ = try await AppSchemaV1.recoverSend(event: event, modelContext: modelContext)
                                recoveryError = nil
                            } catch { recoveryError = error.localizedDescription }
                        }
                    }
                    .disabled(recovering)
                    if recovering { ProgressView() }
                } else if let proofs = event.proofs, !proofs.isEmpty {
                        switch tokenState {
                        case .unknown:
                            Button {
                                checkTokenState(with: proofs)
                            } label: {
                                HStack {
                                    Text("Check token state?")
                                    Spacer()
                                    Image(systemName: "arrow.counterclockwise")
                                }
                            }
                        case .spent:
                            HStack {
                                Text("Token was redeemed.")
                                Spacer()
                                Image(systemName: "checkmark.circle")
                            }
                        case .pending:
                            HStack {
                                Text("Token is pending.")
                                Spacer()
                                Image(systemName: "hourglass")
                            }
                        }
                    }
            }
            
            if let recoveryError {
                Text(recoveryError).foregroundStyle(.secondary)
            }
            if let token {
                TokenShareView(token: token)
            }
        }
    }
    
    private func checkTokenState(with proofs:[Proof]) {
        
        // Check through the mint's chosen connection, not the public address written into the token.
        guard let proofs = token?.proofsByMint.first?.value,
              let mintURLString = token?.proofsByMint.first?.key,
              let url = event.mints?.first?.url ?? URL(string: mintURLString) else {
            return
        }
        
        Task {
            let result = try await CashuSwift.check(proofs, url: url, session: try await NetworkController.shared.session(for: url))
            await MainActor.run {
                withAnimation {
                    if result.allSatisfy({ $0 == CashuSwift.Proof.ProofState.unspent }) {
                        tokenState = .pending
                    } else {
                        tokenState = .spent
                    }
                }
            }
        }
    }
}

struct ReceiveEventSummary: View {
    let event: Event
    
    var body: some View {
        List {
            HStack {
                Text("Received at: ")
                Spacer()
                Text(event.date.formatted())
            }
            HStack {
                Text("Amount: ")
                Spacer()
                AmountView(amount: event.amount ?? 0, unit: event.currencyUnit, showUnit: false)
            }
            HStack {
                Text("Unit: ")
                Spacer()
                Text(event.currencyUnit.currencyCode)
            }
            if let fee = event.inputFee {
                HStack {
                    Text("Swap Fee: ")
                    Spacer()
                    AmountView(amount: fee, unit: event.currencyUnit)
                }
                .foregroundStyle(.secondary)
            }
        }
    }
}

struct RestoreEventSummary: View {
    let event: Event
    
    var body: some View {
        List {
            HStack {
                Text("Restored at: ")
                Spacer()
                Text(event.date.formatted())
            }
            Text(event.longDescription ?? "No description.")
        }
    }
}

struct TransferEventSummary: View {
    let event: Event
    @State private var showDetails = false
    
    var body: some View {
        List {
            Section {
                TransferMintLabel(from: event.transferMints?.from.displayName ?? "Not found",
                                  to: event.transferMints?.to.displayName ?? "Not found")
            } header: {
                Text("Mints")
            }
            
            Section {
                AmountView(amount: event.amount ?? 0, unit: event.currencyUnit)
                    .monospaced()
            } header: {
                Text("Amount")
            }
            
            Section {
                Button {
                    withAnimation {
                        showDetails.toggle()
                    }
                } label: {
                    HStack {
                        if showDetails {
                            Text("Hide details")
                        } else {
                            Text("Show details")
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundColor(.secondary)
                            .font(.footnote)
                            .rotationEffect(.degrees(showDetails ? 90 : 0))
                    }
                    .opacity(0.8)
                }
            }
            
            if showDetails {
                Section {
                    CopyableRow(label: "Quote ID", value: event.bolt11MeltQuote?.quote ?? "nil")
                    CopyableRow(label: "Payment Preimage", value: event.bolt11MeltQuote?.paymentPreimage ?? "nil")
                    CopyableRow(label: "Fee Reserve",
                                value: String(event.bolt11MeltQuote?.feeReserve ?? 0),
                                concealValue: true)
                } header: {
                    Text("Payment")
                }
                
                Section {
                    CopyableRow(label: "Quote ID", value: event.mintQuote?.quote ?? "nil")
                } header: {
                    Text("Ecash Created")
                }
            }
        }
    }
}
