import Foundation
import CashuSwift
import SwiftData

extension AppSchemaV1 {
    enum SendError: LocalizedError {
        case pending, notYet, released, releasedPartially
        var errorDescription: String? {
            switch self {
            case .pending:
                String(localized: "The mint has not confirmed this send. Your funds remain reserved. Open this send in the transaction list to recover it before trying another payment.")
            case .notYet:
                String(localized: "The mint has not confirmed this send yet. Try again in a few minutes.")
            case .released:
                String(localized: "This send did not go through. Its funds are available again.")
            case .releasedPartially:
                String(localized: "This send did not go through. Some of its funds were already spent elsewhere, the rest are available again.")
            }
        }
    }

    @MainActor
    static func createToken(mint: Mint, activeWallet: Wallet, amount: Int, unit: Currency.Unit,
                            memo: String, modelContext: ModelContext, lockingKey: String?, network: NetworkController = .shared) async throws -> CashuSwift.Token {
        func select() throws -> CashuSwift.ProofSelectionResult<Proof> {
            try CashuSwift.selectProofs((mint.proofs ?? []).filter { $0.state == .valid },
                targetAmount: amount, mint: mint, unit: unit.currencyCode.lowercased(),
                purpose: lockingKey == nil ? .tokenTransferUnlocked : .tokenTransferLocked,
                // Change refills missing denominations; at the target (3 of each) any 3 sends up to a third of the balance go out offline.
                denominationTarget: .default)
        }
        func offlineToken(_ selection: CashuSwift.ProofSelectionResult<Proof>) throws -> CashuSwift.Token {
            let token = try CashuSwift.offlineToken(for: selection.selected.sendable(),
                mint: CashuSwift.Mint(url: mint.publicURL, keysets: mint.keysets), memo: memo)
            selection.selected.setState(.pending)
            let event = Event.sendEvent(unit: unit, shortDescription: "Send", wallet: activeWallet, amount: amount,
                token: token, longDescription: "", proofs: selection.selected, memo: memo, mint: mint)
            event.inputFee = 0
            modelContext.insert(event)
            do { try modelContext.save() } catch { modelContext.rollback(); throw error }
            return token
        }

        var selection = try select()
        if selection.kind == .directToken { return try offlineToken(selection) }

        let address = mint.url
        let session = try await network.session(for: address)
        // Other payments may have reserved proofs or advanced counters while Tor started.
        selection = try select()
        if selection.kind == .directToken { return try offlineToken(selection) }
        let destination = CashuSwift.Mint(url: address, keysets: mint.keysets)
        let context = try CashuSwift.prepareSend(inputs: selection.selected.sendable(), mint: destination,
            amount: amount, seed: activeWallet.seed, memo: memo, lockToPublicKey: lockingKey,
            preferredKeepDistribution: selection.changeOutputAmounts)
        let contextData = try JSONEncoder().encode(context)
        let event = Event(date: Date(), unit: unit, shortDescription: "Send", visible: true, kind: .send,
            wallet: activeWallet, amount: amount, proofs: selection.selected, memo: memo, mints: [mint])
        event.sendContextData = contextData
        selection.selected.setState(.pending)
        mint.increaseDerivationCounterForKeysetWithID(context.counterIncrease.keysetID, by: context.counterIncrease.increase)
        modelContext.insert(event)
        do { try modelContext.save() } catch { modelContext.rollback(); throw error }

        let result: CashuSwift.SendResult
        do {
            result = try await CashuSwift.send(context: context, from: destination, session: session)
        } catch let error as CashuError where error.isMintRejection {
            // The mint answered and refused the swap, so it consumed nothing. Ask which inputs are spent elsewhere.
            let states = try? await CashuSwift.check(selection.selected.sendable(), mint: destination, session: session)
            try release(event, states: states, modelContext: modelContext)
            throw error
        } catch {
            // A timeout or cancellation can happen after the mint has consumed the inputs.
            throw SendError.pending
        }
        do { return try completeSend(result, event: event, mint: mint, modelContext: modelContext) }
        catch { throw SendError.pending }
    }

    @MainActor
    static func recoverSend(event: Event, modelContext: ModelContext, network: NetworkController = .shared) async throws -> CashuSwift.Token {
        if let token = event.token { return token }
        guard let data = event.sendContextData, let mint = event.mints?.first else { throw SendError.pending }
        let context = try JSONDecoder().decode(CashuSwift.SendContext.self, from: data)
        guard mint.recognizes(context.mintURL) else { throw SendError.pending }
        let destination = CashuSwift.Mint(url: context.mintURL, keysets: mint.keysets)
        let session = try await network.session(for: destination.url)
        let result = try await CashuSwift.restoreSend(context: context, from: destination, session: session)
        // A second recovery may have completed while this one awaited the mint.
        if let token = event.token { return token }
        if let result { return try completeSend(result, event: event, mint: mint, modelContext: modelContext) }

        // No signatures: the swap has not happened. Wait until no request of ours can still reach the mint.
        guard Date().timeIntervalSince(event.date) > NetworkController.requestLifetime else { throw SendError.notYet }
        let inputs = event.proofs ?? []
        let states = try await CashuSwift.check(inputs.sendable(), mint: destination, session: session)
        guard event.sendContextData != nil else { throw SendError.pending }
        guard states.count == inputs.count, !states.contains(.pending) else { throw SendError.pending }
        try release(event, states: states, modelContext: modelContext)
        throw states.contains(.spent) ? SendError.releasedPartially : SendError.released
    }

    /// Returns the reserved inputs of a swap that never happened and hides the empty send.
    @MainActor
    private static func release(_ event: Event, states: [CashuSwift.Proof.ProofState]?, modelContext: ModelContext) throws {
        let inputs = event.proofs ?? []
        for (index, proof) in inputs.enumerated() {
            let remote = states?.count == inputs.count ? states![index] : .unspent
            proof.state = remote == .spent ? .spent : remote == .pending ? .pending : .valid
        }
        event.proofs = []
        event.sendContextData = nil
        event.visible = false
        do { try modelContext.save() } catch { modelContext.rollback(); throw error }
    }

    @MainActor
    private static func completeSend(_ result: CashuSwift.SendResult, event: Event, mint: Mint,
                                     modelContext: ModelContext) throws -> CashuSwift.Token {
        do {
            let inputs = event.proofs ?? []
            event.inputFee = inputs.sum.saturatingSubtract(result.send.sum).saturatingSubtract(result.change.sum)
            inputs.setState(.spent)
            try mint.addProofs(result.change, to: modelContext, state: .valid, increaseDerivationCounter: false)
            event.proofs = try mint.addProofs(result.send, to: modelContext, state: .pending, increaseDerivationCounter: false)
            // The swap used the connection address; recipients need an address they can reach.
            let token = CashuSwift.Token(proofs: [mint.publicURL.absoluteString: result.token.proofsByMint.values.flatMap { $0 }],
                                         unit: result.token.unit, memo: result.token.memo)
            event.token = token
            event.sendContextData = nil
            try modelContext.save()
            return token
        } catch {
            modelContext.rollback()
            throw error
        }
    }
}

extension CashuError {
    /// The mint answered and refused the request, so it changed nothing.
    var isMintRejection: Bool {
        switch self {
        case .alreadySpent, .transactionUnbalanced, .blindedMessageAlreadySigned, .keysetInactive,
             .unitIsNotSupported, .amountOutsideOfLimitRange, .proofsPending, .outputsPending,
             .duplicateInputs, .duplicateOutputs, .keysetUnknown, .keysetExpired: true
        default: false
        }
    }
}

/// A token made in the app for a send started in Messages, waiting to be inserted into that conversation.
enum MessagesHandoff {
    private static var defaults: UserDefaults? { UserDefaults(suiteName: NetworkController.appGroupID) }
    private static let conversationKey = "MessagesHandoffConversation"
    private static let tokenKey = "MessagesHandoffToken"
    private static let dateKey = "MessagesHandoffDate"

    static var isWaiting: Bool { defaults?.string(forKey: conversationKey) != nil }

    static func begin(conversation: UUID) {
        defaults?.removeObject(forKey: tokenKey)
        defaults?.set(conversation.uuidString, forKey: conversationKey)
        defaults?.set(Date(), forKey: dateKey)
    }

    static func complete(token: String) {
        guard isWaiting else { return }
        defaults?.set(token, forKey: tokenKey)
    }

    /// Hands the token over once, only to the conversation that asked for it and only for a short while.
    static func take(for conversation: UUID) -> String? {
        guard let defaults, defaults.string(forKey: conversationKey) == conversation.uuidString,
              let token = defaults.string(forKey: tokenKey) else { return nil }
        let fresh = (defaults.object(forKey: dateKey) as? Date).map { Date().timeIntervalSince($0) < 900 } ?? false
        for key in [conversationKey, tokenKey, dateKey] { defaults.removeObject(forKey: key) }
        return fresh ? token : nil
    }
}
