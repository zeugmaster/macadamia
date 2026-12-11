import Foundation
import CashuSwift
import SwiftData

extension AppSchemaV1 {
    /// Swaps `token` into `mint` and records the receive event. The derivation counter is
    /// reserved and saved before the swap, so overlapping receives and sends never reuse
    /// outputs (the mint would reject the second one with 11008).
    @MainActor
    @discardableResult
    static func receive(token: CashuSwift.Token, mint: Mint, wallet: Wallet,
                        modelContext: ModelContext, network: NetworkController = .shared) async throws -> Event {
        let address = mint.url
        let session = try await network.session(for: address)
        // Snapshot the keysets only after the await: other operations may have advanced counters meanwhile.
        let context = try CashuSwift.prepareReceive(token: token,
                                                    of: CashuSwift.Mint(url: address, keysets: mint.keysets),
                                                    seed: wallet.seed,
                                                    privateKey: wallet.privateKeyData.map { String(bytes: $0) })
        mint.increaseDerivationCounterForKeysetWithID(context.counterIncrease.keysetID,
                                                      by: context.counterIncrease.increase)
        try modelContext.save()

        let result = try await CashuSwift.receive(context: context, session: session)
        let proofs = try mint.addProofs(result.proofs, to: modelContext, increaseDerivationCounter: false)
        let event = Event.receiveEvent(unit: Unit(code: token.unit),
                                       shortDescription: "Receive",
                                       wallet: wallet,
                                       amount: proofs.sum,
                                       longDescription: "",
                                       proofs: proofs,
                                       memo: token.memo,
                                       mint: mint,
                                       redeemed: true)
        event.inputFee = token.sum().saturatingSubtract(proofs.sum)
        modelContext.insert(event)
        try modelContext.save()
        return event
    }
}
