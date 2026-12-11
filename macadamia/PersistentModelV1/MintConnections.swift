import CashuSwift
import Foundation
import SwiftData

extension URL {
    func matches(_ url: URL) -> Bool {
        let schemeMatch = self.scheme?.lowercased() == url.scheme?.lowercased()
        let hostMatch = self.host()?.lowercased() == url.host()?.lowercased()
        let portMatch = effectivePort(self) == effectivePort(url)
        let pathMatch = normalizedPath(self) == normalizedPath(url)

        return schemeMatch && hostMatch && portMatch && pathMatch
    }

    private func effectivePort(_ url: URL) -> Int? {
        if let port = url.port {
            return port
        }

        switch url.scheme?.lowercased() {
        case "http":
            return 80
        case "https":
            return 443
        default:
            return nil
        }
    }

    private func normalizedPath(_ url: URL) -> String {
        let path = url.path.isEmpty ? "/" : url.path

        guard path.count > 1, path.hasSuffix("/") else {
            return path
        }

        return String(path.dropLast())
    }
}

extension AppSchemaV1.Mint {
    var connectionAddresses: [URL] {
        ([url] + (alternateURLs ?? [])).reduce(into: []) { result, address in
            if !result.contains(where: { $0.matches(address) }) { result.append(address) }
        }
    }

    /// Tokens, payment requests and backups name an address other wallets can reach; onion is a private connection choice.
    var publicURL: URL { connectionAddresses.first { !NetworkController.isOnion($0) } ?? url }

    func recognizes(_ address: URL) -> Bool {
        connectionAddresses.contains { $0.matches(address) }
    }

    func recognizes(_ address: String?) -> Bool {
        guard let address, let url = URL(string: address) else { return false }
        return recognizes(url)
    }
}

/// Stored in the encrypted mint-list backup; the first address remains compatible with older wallets.
struct MintConnection: Codable, Sendable, Equatable {
    let url: URL
    var alternateURLs: [URL] = []

    init(url: URL, alternateURLs: [URL] = []) {
        self.url = url
        self.alternateURLs = alternateURLs
    }

    init(_ mint: Mint) {
        self.init(url: mint.url, alternateURLs: mint.connectionAddresses.filter { !$0.matches(mint.url) })
    }
}

extension AppSchemaV1.Event {
    func connectionSnapshot(for mint: Mint) -> CashuSwift.Mint {
        CashuSwift.Mint(url: connectionURLs?[mint.mintID.uuidString] ?? mint.url, keysets: mint.keysets)
    }
}

@MainActor
enum MintConnections {
    enum Error: LocalizedError {
        case unverifiedAddress, walletChanged

        var errorDescription: String? {
            switch self {
            case .unverifiedAddress:
                String(localized: "This address could not be verified as another connection to your mint. Your existing mint is unchanged. Try again when its current address is available.")
            case .walletChanged:
                String(localized: "The wallet changed while checking this address. Please try again.")
            }
        }
    }

    enum Resolution {
        case ready(Mint)
        case change(Change)
    }

    @MainActor
    struct Change {
        let mint: Mint
        let address: URL
        let keysets: [CashuSwift.Keyset]?

        /// Keeping the current address still remembers the verified one, so tokens naming it can be redeemed.
        func apply(in context: ModelContext, useNewAddress: Bool = true) throws {
            guard mint.wallet?.active == true, !mint.isDeleted else { throw Error.walletChanged }
            _ = try NetworkController.route(for: address, torOnly: NetworkController.shared.torOnly)
            if let keysets {
                let candidate = CashuSwift.Mint(url: address, keysets: keysets)
                guard sharesKeys(mint.keysets, keysets),
                      mint.wallet?.mints.filter({ $0.mintID != mint.mintID }).keysetCollisions(with: candidate) == nil else {
                    throw Error.unverifiedAddress
                }
            } else if !mint.recognizes(address) {
                throw Error.unverifiedAddress
            }
            let addresses = mint.connectionAddresses + (mint.recognizes(address) ? [] : [address])
            let primary = useNewAddress ? address : mint.url
            // Pin legacy pending events before changing the address they previously inherited.
            for event in mint.events ?? [] where [.pendingMint, .pendingMelt, .pendingTransfer].contains(event.kind) {
                var endpoints = event.connectionURLs ?? [:]
                if endpoints[mint.mintID.uuidString] == nil {
                    endpoints[mint.mintID.uuidString] = mint.url
                    event.connectionURLs = endpoints
                }
            }
            if let keysets { mint.mergeKeysets(keysets) }
            mint.url = primary
            mint.alternateURLs = addresses.filter { !$0.matches(primary) }
            if mint.hidden, let wallet = mint.wallet { wallet.mints.setHidden(false, for: mint) }
            do { try context.save() } catch { context.rollback(); throw error }
        }
    }

    /// Resolve aliases before insertion. Only an existing trusted endpoint can endorse a new one.
    static func prepare(url: URL, wallet: Wallet, in context: ModelContext,
                        replacing expected: Mint? = nil, network: NetworkController = .shared) async throws -> Resolution {
        _ = try NetworkController.route(for: url, torOnly: network.torOnly)
        guard wallet.active else { throw Error.walletChanged }
        if let known = wallet.mints.first(where: { $0.recognizes(url) }) {
            guard expected == nil || expected?.mintID == known.mintID else { throw Error.unverifiedAddress }
            if known.url.matches(url) {
                if known.hidden { wallet.mints.setHidden(false, for: known) }
                try context.save()
                return .ready(known)
            }
            return .change(Change(mint: known, address: url, keysets: nil))
        }

        let candidate = try await CashuSwift.loadMint(url: url, session: network.session(for: url))
        try Task.checkCancellation()
        guard wallet.active else { throw Error.walletChanged }
        guard !candidate.keysets.isEmpty, candidate.keysets.allSatisfy(\.validID) else {
            throw Error.unverifiedAddress
        }
        let collisions = wallet.mints.keysetCollisions(with: candidate) ?? []
        if let known = collisions.first {
            guard collisions.count == 1, sharesKeys(known.keysets, candidate.keysets) else {
                // Same keyset IDs with different keys: a different mint, possibly imitating one of yours.
                guard expected == nil else { throw Error.unverifiedAddress }
                throw AppSchemaV1.keysetCollisionError(collisions)
            }
            guard expected == nil || expected?.mintID == known.mintID else { throw Error.unverifiedAddress }
            if !known.recognizes(url) {
                // Never trust a claim made only by the candidate: public metadata is copyable.
                let trusted = CashuSwift.Mint(known)
                let info: CashuSwift.Mint.Info
                do {
                    info = try await CashuSwift.loadMintInfo(from: trusted, session: network.session(for: trusted.url))
                } catch {
                    try Task.checkCancellation()
                    throw Error.unverifiedAddress
                }
                guard info.urls?.contains(where: { URL(string: $0)?.matches(url) == true }) == true else {
                    throw Error.unverifiedAddress
                }
            }
            try Task.checkCancellation()
            guard wallet.active, !known.isDeleted else { throw Error.walletChanged }
            return .change(Change(mint: known, address: url, keysets: candidate.keysets))
        }
        guard expected == nil else { throw Error.unverifiedAddress }
        return .ready(try AppSchemaV1.addMint(candidate, to: context))
    }

    nonisolated static func sharesKeys(_ trusted: [CashuSwift.Keyset], _ candidate: [CashuSwift.Keyset]) -> Bool {
        candidate.contains { remote in
            trusted.contains { $0.keysetID == remote.keysetID && $0.keys == remote.keys && $0.unit == remote.unit }
        }
    }
}
