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
    @State private var redeeming: NostrMessage?
    @State private var shownEvent: Event?

    private enum Status {
        case redeemed, spent, pending, unspent, unknownMint, unavailable, checking, tokenMissing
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
                NavigationLink(destination: NostrKeyListView()) {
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
        // Sheets, not pushes: pushing RedeemView (dismiss + @Query) from this List spins the
        // Settings NavigationStack in an endless update loop.
        .sheet(item: $redeeming) { message in
            NavigationStack {
                RedeemView(tokenString: message.tokenString ?? "") {
                    message.outcome = .redeemed
                    try? modelContext.save()
                }
            }
            // RedeemView leaves via dismissToRoot after success; here that closes the sheet
            .environment(\.dismissToRoot, DismissToRootAction({ @MainActor in redeeming = nil }))
        }
        .sheet(item: $shownEvent) { event in
            NavigationStack {
                ReceiveEventSummary(event: event)
            }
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
            statusLabel(status)
        }
        .contentShape(Rectangle())

        if let action = action(for: message, status: status) {
            Button(action: action) {
                HStack {
                    content
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)
        } else {
            content
        }
    }

    @ViewBuilder
    private func statusLabel(_ status: Status) -> some View {
        switch status {
        case .redeemed: Text("Redeemed").foregroundStyle(.green)
        case .spent: Text("Spent").foregroundStyle(.secondary)
        case .pending: Text("Pending").foregroundStyle(.orange)
        case .unspent: Text("Unspent")
        case .unknownMint: Text("Unknown mint").foregroundStyle(.orange)
        case .unavailable: Text("Couldn't check").foregroundStyle(.secondary)
        case .checking: ProgressView()
        case .tokenMissing: Text("Token not stored").foregroundStyle(.secondary)
        }
    }

    private func status(of message: NostrMessage) -> Status {
        switch message.outcome {
        case .redeemed: return .redeemed
        case .spent: return .spent
        case _ where message.tokenString == nil: return .tokenMissing
        case .unknownMint: return .unknownMint
        case .received, .failed: return liveStates[message.messageID] ?? .checking
        }
    }

    private func action(for message: NostrMessage, status: Status) -> (() -> Void)? {
        switch status {
        case .unspent, .unknownMint, .unavailable:
            return { redeeming = message }
        case .redeemed:
            guard let eventID = message.eventID,
                  let event = try? modelContext.fetch(FetchDescriptor<Event>(predicate: #Predicate<Event> { $0.eventID == eventID })).first
            else { return nil }
            return { shownEvent = event }
        default:
            return nil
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

#if DEBUG
#Preview {
    NavigationStack {
        NostrInbox()
            .previewEnvironment()
    }
}
#endif
