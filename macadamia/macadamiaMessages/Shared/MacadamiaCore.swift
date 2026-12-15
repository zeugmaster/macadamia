import Foundation
import SwiftData
import CashuSwift

// MARK: - Core Wallet Operations
extension AppSchemaV1.Wallet {
    /// Get total balance across all mints
    func totalBalance() -> Int {
        return mints.filter { !$0.hidden }.reduce(0) { sum, mint in
            sum + (mint.proofs?.filter { $0.state == .valid }.sum ?? 0)
        }
    }
}

// MARK: - Core Mint Operations
extension AppSchemaV1.Mint {
    /// Get balance for this specific mint
    func balance() -> Int {
        return proofs?.filter { $0.state == .valid }.sum ?? 0
    }
}

// MARK: - Array Extensions
extension Array where Element == AppSchemaV1.Proof {
    var sum: Int {
        saturatingSum(\.amount)
    }
}
