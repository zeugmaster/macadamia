import Foundation
import CashuSwift
import SwiftData
import OSLog

fileprivate let mintLogger = Logger(subsystem: "macadamia", category: "Mint")

extension AppSchemaV1.Mint {
    
    var supportedUnits: [Currency.Unit] {
        var units = [Currency.Unit]()
        var seenUnitCodes = Set<String>()
        for unitString in self.keysets.filter(\.active)
                                      .map(\.unit) {
            let unit = Currency.Unit(code: unitString)
            let code = unit.currencyCode.lowercased()
            guard !seenUnitCodes.contains(code) else { continue }
            seenUnitCodes.insert(code)
            units.append(unit)
        }
        return units
    }
    
    /// Proofs worth at least `amount` plus their own input fee. Uses the library selector: the old
    /// subset-sum table was sized by the whole balance and ran out of memory on large balances.
    func select(allProofs:[Proof]? = nil, amount:Int, unit:Unit) -> (selected:[Proof], fee:Int)? {
        let proofs = (allProofs ?? (self.proofs ?? [])).filter { $0.currencyUnit == unit && $0.state == .valid && $0.mint == self }
        do {
            let selection = try CashuSwift.selectProofs(proofs, targetAmount: amount, mint: self,
                                                        unit: unit.currencyCode.lowercased(), purpose: .swap)
            return (selection.selected, selection.inputFee)
        } catch {
            mintLogger.info("no input selection for \(amount) \(unit.currencyCode): \(error)")
            return nil
        }
    }
    
    func increaseDerivationCounterForKeysetWithID(_ keysetID:String, by n:Int) {
        if let index = self.keysets.firstIndex(where: { $0.keysetID == keysetID }) {
            var keyset = self.keysets[index]
            keyset.derivationCounter += n
            self.keysets[index] = keyset
        }
        mintLogger.debug("increased counter for keyset \(keysetID) by \(n)")
    }
    
    /// Takes the mint's current keyset list without ever moving a counter backwards or forgetting a
    /// keyset: NUT-13 counters are per keyset and may have advanced while the list was being fetched,
    /// and proofs or pending melt change can still reference a keyset the mint no longer lists.
    func mergeKeysets(_ remote: [CashuSwift.Keyset]) {
        for var keyset in remote {
            if let index = keysets.firstIndex(where: { $0.keysetID == keyset.keysetID }) {
                keyset.derivationCounter = max(keyset.derivationCounter, keysets[index].derivationCounter)
                keysets[index] = keyset
            } else {
                keysets.append(keyset)
            }
        }
    }
    
    func setDerivationCounterForKeysetWithID(_ keysetID:String, to value:Int) {
        if let index = self.keysets.firstIndex(where: { $0.keysetID == keysetID }) {
            var updatedKeysets = self.keysets
            updatedKeysets[index].derivationCounter = value
            self.keysets = updatedKeysets
        }
    }
    
    @MainActor
    @discardableResult
    func addProofs(_ proofs: [CashuSwift.Proof],
                   to context: ModelContext,
                   state: Proof.State = .valid,
                   increaseDerivationCounter: Bool = true) throws -> [Proof]  {
        
        // check for duplicates within passed array
        let uniqueCs = Set(proofs.map(\.C))
        guard proofs.count == uniqueCs.count else {
            throw macadamiaError.databaseError("This operation contained duplicate ecash proofs.")
        }
        
        guard let wallet = self.wallet else {
            throw macadamiaError.databaseError("No wallet associated with mint when trying to save \(proofs.count)")
        }
        
        let Cs = self.proofs?.map(\.C) ?? []
        
        let internalRepresentation:[Proof] = try proofs.compactMap { p in
            if Cs.contains(p.C) {
                mintLogger.warning("tried to add proof with duplicate C \(p.C) to the database for mint \(self.url). will be skipped.")
                return nil
            }
            
            guard let keyset = self.keysets.first(where: { $0.keysetID == p.keysetID }) else {
                throw macadamiaError.databaseError("Keyset \(p.keysetID.prefix(16)) of proof could not be found on mint \(self.url.absoluteString).")
            }
            
            return Proof(p,
                         unit: Unit(code: keyset.unit),
                         inputFeePPK: keyset.inputFeePPK,
                         state: state,
                         mint: self,
                         wallet: wallet)
        }
        
        if increaseDerivationCounter {
            let ids = Set(proofs.map(\.keysetID))
            for id in ids {
                let count = proofs.filter({ $0.keysetID == id }).count
                self.increaseDerivationCounterForKeysetWithID(id, by: count)
            }
        }
        
        internalRepresentation.forEach({ context.insert($0) })
        print("added \(internalRepresentation.count) proofs to db")
        return internalRepresentation
    }
    
    /// Information about safe transfer limits for this mint
    struct TransferLimits {
        let totalBalance: Int
        let maxTransferable: Int
        let reservedForFees: Int
        
        var canTransferAll: Bool {
            maxTransferable >= totalBalance
        }
    }
    
    /// Calculate safe transfer limits accounting for melt fees and input fees
    func transferLimits(for unit: Unit = .sat) -> TransferLimits {
        let balance = self.balance(for: unit)
        
        guard balance > 0 else {
            return TransferLimits(totalBalance: 0, maxTransferable: 0, reservedForFees: 0)
        }
        
        // Get all valid proofs for fee calculation
        let proofs = self.proofs?.filter { $0.currencyUnit == unit && $0.state == .valid } ?? []
        
        // Calculate estimated input fees (proofs that would be spent)
        let estimatedInputFee = proofs.saturatingSum(\.inputFeePPK) / 1000
        
        // Conservative estimate for melt quote fee (typically 0-100 sats)
        let estimatedMeltFee = 100
        
        // Safety margin: 2% of balance or minimum 50 sats
        let safetyMargin = max(50, balance / 50)
        
        // Total amount to reserve
        var reserved = estimatedInputFee + estimatedMeltFee + safetyMargin
        
        // Cap reserve at 2% of balance to ensure it's a low single-digit percentage
        let maxReservePercentage = balance / 50  // 2%
        reserved = min(reserved, maxReservePercentage)
        
        // Maximum safe transferable amount
        let maxTransferable = max(0, balance - reserved)
        
        return TransferLimits(
            totalBalance: balance,
            maxTransferable: maxTransferable,
            reservedForFees: reserved
        )
    }
}
