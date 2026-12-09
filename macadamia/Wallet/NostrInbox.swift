//
//  NostrInbox.swift
//  macadamia
//
//  Created by zm on 16.11.26.
//

import SwiftUI
import SwiftData
import CashuSwift

/// Payments received as Nostr DMs, with the state of their token and a way to redeem
/// the ones the wallet could not redeem on its own.
struct NostrInbox: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var nostrService: NostrService

    @Query(filter: #Predicate<Wallet> { wallet in
        wallet.active == true
    }) private var wallets: [Wallet]

    @Query(sort: \NostrMessage.dateReceived, order: .reverse) private var allMessages: [NostrMessage]

    /// Proof state from the mint for messages not yet redeemed; absent while checking.
    @State private var liveStates: [String: Status] = [:]

    enum Status: Hashable {
        case redeemed, spent, pending, unspent, unknownMint, unavailable, checking, tokenMissing, declined

        @ViewBuilder
        var label: some View {
            switch self {
            case .redeemed: Text("Redeemed").foregroundStyle(.green)
            case .spent: Text("Spent").foregroundStyle(.secondary)
            case .pending: Text("Pending").foregroundStyle(.orange)
            case .unspent: Text("Unspent")
            case .unknownMint: Text("Unknown mint").foregroundStyle(.orange)
            case .unavailable: Text("Couldn't check").foregroundStyle(.secondary)
            case .checking: ProgressView()
            case .tokenMissing: Text("Token not stored").foregroundStyle(.secondary)
            case .declined: Text("Declined").foregroundStyle(.secondary)
            }
        }
    }

    private var messages: [NostrMessage] {
        allMessages.filter { $0.keypair?.wallet?.walletID == wallets.first?.walletID }
    }

    var body: some View {
        List {
            Section {
                if messages.isEmpty {
                    Text("No payments received via Nostr yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(messages) { message in
                    row(message)
                }
            } footer: {
                Text("Payments sent to your payment requests over Nostr. They are redeemed automatically when their mint is in your wallet.")
            }

            Section {
                NavigationLink(value: NostrRoute.receiveKeys) {
                    Text("Receive Keys")
                }
            } footer: {
                Text("A one-time key is generated for every payment request. Keys receive payments for 90 days.")
            }
        }
        .navigationTitle("Inbox")
        .navigationBarTitleDisplayMode(.inline)
        .task { await checkStates() }
        .refreshable {
            if nostrService.hasRelayPool { nostrService.reconnect() }
            nostrService.processInbox()
            await checkStates()
        }
    }

    // MARK: - Rows

    @ViewBuilder
    private func row(_ message: NostrMessage) -> some View {
        let status = status(of: message)
        let token = try? message.tokenString?.deserializeToken()
        let content = HStack {
            VStack(alignment: .leading, spacing: 4) {
                if let token {
                    AmountView(amount: token.sum(), unit: Unit(code: token.unit))
                    if let host = token.proofsByMint.keys.first.flatMap({ URL(string: $0)?.host() }) {
                        Text(host)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let memo = token.memo, !memo.isEmpty {
                        Text(memo)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(message.dateReceived.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            status.label
        }

        NavigationLink(value: route(for: message, status: status)) { content }
    }

    private func status(of message: NostrMessage) -> Status {
        switch message.outcome {
        case .redeemed: return .redeemed
        case .spent: return .spent
        case _ where message.tokenString == nil: return .tokenMissing
        case .declined: return .declined
        case .unknownMint: return .unknownMint
        case .received, .failed: return liveStates[message.messageID] ?? .checking
        }
    }

    /// Redeemable payments open the redeem screen (a declined one too, to undo the decline),
    /// redeemed ones their history entry, the rest a read-only summary.
    private func route(for message: NostrMessage, status: Status) -> NostrRoute {
        switch status {
        case .unspent, .unknownMint, .unavailable, .checking, .declined:
            return .redeem(message)
        case .redeemed:
            if let eventID = message.eventID,
               let event = try? modelContext.fetch(FetchDescriptor<Event>(predicate: #Predicate<Event> { $0.eventID == eventID })).first {
                return .event(event)
            }
            return .payment(message, status)
        case .spent, .pending, .tokenMissing:
            return .payment(message, status)
        }
    }

    // MARK: - Proof States

    /// Asks each known mint once for the state of all its unredeemed tokens. Unknown mints
    /// are not contacted.
    private func checkStates() async {
        guard let wallet = wallets.first else { return }
        var batches = [UUID: (mint: Mint, entries: [(id: String, proofs: [CashuSwift.Proof])])]()
        for message in messages where message.outcome == .received || message.outcome == .failed {
            guard let token = try? message.tokenString?.deserializeToken(),
                  let entry = token.proofsByMint.first,
                  let mint = wallet.mints.first(where: { $0.recognizes(entry.key) && !$0.hidden }) else { continue }
            batches[mint.mintID, default: (mint, [])].entries.append((message.messageID, entry.value))
        }

        for (mint, entries) in batches.values {
            let proofs = entries.flatMap(\.proofs)
            do {
                let session = try await NetworkController.shared.session(for: mint.url)
                let states = try await CashuSwift.check(proofs,
                                                        mint: CashuSwift.Mint(url: mint.url, keysets: mint.keysets),
                                                        session: session)
                guard states.count == proofs.count else { throw CashuError.unknownError("Incomplete proof state response") }
                var rest = states[...]
                for entry in entries {
                    let own = rest.prefix(entry.proofs.count)
                    rest = rest.dropFirst(entry.proofs.count)
                    liveStates[entry.id] = own.contains(.spent) ? .spent : own.contains(.pending) ? .pending : .unspent
                }
            } catch {
                for entry in entries { liveStates[entry.id] = .unavailable }
            }
        }

        // Spent elsewhere: stop retrying. A redeem that finishes later still records .redeemed.
        for message in messages where !message.outcome.isTerminal && liveStates[message.messageID] == .spent {
            message.outcome = .spent
        }
        try? modelContext.save()
    }
}

/// A received payment that can't be redeemed: spent, pending, or received before tokens were stored.
struct NostrPaymentDetail: View {
    let message: NostrMessage
    let status: NostrInbox.Status

    var body: some View {
        let token = try? message.tokenString?.deserializeToken()
        List {
            if let tokenString = message.tokenString {
                Section {
                    TokenText(text: tokenString)
                        .frame(idealHeight: 60)
                } header: {
                    Text("cashu Token")
                }
            }
            Section {
                if let token {
                    LabeledContent("Amount") { AmountView(amount: token.sum(), unit: Unit(code: token.unit)) }
                    if let host = token.proofsByMint.keys.first.flatMap({ URL(string: $0)?.host() }) {
                        LabeledContent("Mint", value: host)
                    }
                    if let memo = token.memo, !memo.isEmpty {
                        LabeledContent("Memo", value: memo)
                    }
                }
                LabeledContent("Received", value: message.dateReceived.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("Status") { status.label }
            }
        }
        .navigationTitle("Payment")
        .navigationBarTitleDisplayMode(.inline)
    }
}

#if DEBUG
#Preview {
    NavigationStack {
        NostrInbox()
            .previewEnvironment()
    }
}
#endif
