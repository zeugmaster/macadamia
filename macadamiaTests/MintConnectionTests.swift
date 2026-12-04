import CashuSwift
import BIP39
import SwiftData
import XCTest
@testable import macadamia

@MainActor
final class MintConnectionTests: XCTestCase {
    private let publicKey = "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"

    private func keyset() throws -> CashuSwift.Keyset {
        let key = try JSONDecoder().decode(CashuSwift.Keyset.self, from: Data("""
            {"id":"000f715baf5d4c2e","unit":"sat","active":true,"keys":{"1":"\(publicKey)"}}
            """.utf8))
        XCTAssertTrue(key.validID)
        return key
    }

    private func wallet(url: URL, hidden: Bool = false) throws -> (ModelContainer, Wallet, Mint) {
        let container = try ModelContainer(for: Wallet.self, Mint.self, Proof.self, Event.self, NostrKeypair.self, NostrMessage.self,
                                          configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let wallet = Wallet(mnemonic: "test", seed: String(repeating: "ab", count: 64))
        wallet.active = true
        var key = try keyset()
        key.derivationCounter = 17
        let mint = Mint(url: url, keysets: [key])
        mint.nickName = "Existing mint"
        mint.hidden = hidden
        mint.wallet = wallet
        container.mainContext.insert(wallet)
        container.mainContext.insert(mint)
        try container.mainContext.save()
        return (container, wallet, mint)
    }

    private func candidate() throws -> MintHTTPStub {
        let key = try keyset()
        let encoded = try JSONEncoder().encode(key)
        let response = Data("{\"keysets\":[".utf8) + encoded + Data("]}".utf8)
        return try MintHTTPStub { request in
            XCTAssertTrue(request.url!.path.hasPrefix("/v1/keys"))
            return response
        }
    }

    func testVerifiedAlternateRequiresConfirmationAndPreservesIdentityAndCounters() async throws {
        let alternate = try candidate()
        let original = try MintHTTPStub { request in
            XCTAssertEqual(request.url?.path, "/v1/info")
            return try JSONSerialization.data(withJSONObject: ["urls": [alternate.url.absoluteString]])
        }
        defer { alternate.remove(); original.remove() }
        let (container, wallet, mint) = try wallet(url: original.url)
        let id = mint.mintID
        let resolution = try await MintConnections.prepare(url: alternate.url, wallet: wallet,
            in: container.mainContext, network: original.network)
        guard case .change(let change) = resolution else { return XCTFail("Expected confirmation") }
        XCTAssertEqual(mint.url, original.url)
        XCTAssertEqual(wallet.mints.count, 1)
        XCTAssertFalse(mint.recognizes(alternate.url), "verification alone does not select or trust a new address")
        mint.hidden = true
        try change.apply(in: container.mainContext, useNewAddress: false)
        XCTAssertFalse(mint.hidden, "keeping the current address still restores a removed mint")
        XCTAssertEqual(mint.url, original.url)
        XCTAssertTrue(mint.recognizes(alternate.url), "keeping the current address still remembers the verified one")
        mint.keysets[0].derivationCounter = 29 // a payment advanced it during verification
        try change.apply(in: container.mainContext)
        XCTAssertEqual(mint.url, alternate.url)
        XCTAssertEqual(mint.mintID, id)
        XCTAssertEqual(mint.nickName, "Existing mint")
        XCTAssertEqual(mint.keysets[0].derivationCounter, 29)
        XCTAssertTrue(mint.recognizes(original.url))
        XCTAssertTrue(wallet.mints.containsMatch(with: original.url))
        XCTAssertEqual(wallet.mints.acceptedByPaymentRequest(mintURLs: [original.url.absoluteString]).map(\.mintID), [id])
        XCTAssertTrue(mint.matches(CashuSwift.Mint(url: original.url, keysets: mint.keysets)))
        XCTAssertEqual(original.requests.count, 1)
    }

    func testCopiedKeysWithoutTrustedEndorsementAreRejectedIncludingHiddenMints() async throws {
        for hidden in [false, true] {
            let alternate = try candidate()
            let original = try MintHTTPStub { _ in Data("{\"urls\":[]}".utf8) }
            defer { alternate.remove(); original.remove() }
            let (container, wallet, mint) = try wallet(url: original.url, hidden: hidden)
            do {
                _ = try await MintConnections.prepare(url: alternate.url, wallet: wallet,
                    in: container.mainContext, network: original.network)
                XCTFail("Copied keys must not establish an alias")
            } catch { XCTAssertTrue(error is MintConnections.Error) }
            XCTAssertEqual(mint.url, original.url)
            XCTAssertEqual(mint.hidden, hidden)
            XCTAssertEqual(wallet.mints.count, 1)
            XCTAssertEqual(mint.keysets[0].derivationCounter, 17)
            XCTAssertThrowsError(try AppSchemaV1.addMint(CashuSwift.Mint(url: alternate.url, keysets: mint.keysets), to: container.mainContext))
        }
    }

    func testUnavailableTrustedEndpointLeavesMintUnchanged() async throws {
        let alternate = try candidate()
        let original = try MintHTTPStub { _ in throw URLError(.timedOut) }
        defer { alternate.remove(); original.remove() }
        let (container, wallet, mint) = try wallet(url: original.url)
        do {
            _ = try await MintConnections.prepare(url: alternate.url, wallet: wallet, in: container.mainContext, network: original.network)
            XCTFail("An unavailable original cannot endorse a new endpoint")
        } catch { XCTAssertTrue(error is MintConnections.Error) }
        XCTAssertEqual(mint.url, original.url)
        XCTAssertNil(mint.alternateURLs)
    }

    func testKnownAddressRestoresHiddenMintAndSwitchesBackWithoutNetworking() async throws {
        let stub = try MintHTTPStub { _ in XCTFail("Known addresses do not need a lookup"); throw URLError(.notConnectedToInternet) }
        defer { stub.remove() }
        let (container, wallet, mint) = try wallet(url: stub.url, hidden: true)
        let alternate = URL(string: "https://previous.example")!
        mint.alternateURLs = [alternate]
        guard case .change(let change) = try await MintConnections.prepare(url: alternate, wallet: wallet,
            in: container.mainContext, network: stub.network) else { return XCTFail("Expected a connection choice") }
        try change.apply(in: container.mainContext)
        XCTAssertFalse(mint.hidden)
        XCTAssertEqual(wallet.mints.count, 1)
        XCTAssertEqual(mint.keysets[0].derivationCounter, 17)
        guard case .ready(let same) = try await MintConnections.prepare(url: alternate, wallet: wallet,
            in: container.mainContext, network: stub.network) else { return XCTFail("Expected existing mint") }
        XCTAssertEqual(same.mintID, mint.mintID)
        XCTAssertTrue(stub.requests.isEmpty)
    }

    func testAddressAssociationsPersistAndBackupsRemainCompatible() throws {
        let (container, _, mint) = try wallet(url: URL(string: "https://current.example")!)
        mint.alternateURLs = [URL(string: "https://previous.example")!]
        try container.mainContext.save()
        let otherContext = ModelContext(container)
        let saved = try XCTUnwrap(otherContext.fetch(FetchDescriptor<Mint>()).first)
        XCTAssertEqual(saved.alternateURLs, mint.alternateURLs)
        let connection = MintConnection(saved)
        let payload = MintListPayload(mints: [saved.url.absoluteString], timestamp: 1, connections: [connection])
        let decoded = try JSONDecoder().decode(MintListPayload.self, from: JSONEncoder().encode(payload))
        XCTAssertEqual(decoded.restoredConnections, [connection])
        let legacy = try JSONDecoder().decode(MintListPayload.self,
            from: Data("{\"mints\":[\"https://legacy.example\"],\"timestamp\":1}".utf8))
        XCTAssertEqual(legacy.restoredConnections, [MintConnection(url: URL(string: "https://legacy.example")!)])
        let mnemonic = try Mnemonic(phrase: Array(repeating: "abandon", count: 11) + ["about"])
        let restored = macadamiaApp.assembleRestoredWallet(from: [
            MintRestoreResult(mintURL: connection.url, keysets: mint.keysets, keysetResults: [],
                              dleqPassed: true, alternateURLs: connection.alternateURLs)
        ], mnemonic: mnemonic)
        XCTAssertEqual(restored.mints.count, 1)
        XCTAssertTrue(restored.mints[0].recognizes(connection.alternateURLs[0]))
    }

    func testChangingAddressPreservesLegacyPendingEndpointsAcrossSwitches() async throws {
        let stub = try MintHTTPStub { _ in XCTFail("Known addresses need no lookup"); throw URLError(.notConnectedToInternet) }
        defer { stub.remove() }
        let (container, wallet, mint) = try wallet(url: stub.url)
        let alternate = URL(string: "https://alternate.example")!
        mint.alternateURLs = [alternate]
        let events = [Event.Kind.pendingMint, .pendingMelt, .pendingTransfer].map { kind in
            let event = Event(date: Date(), unit: .sat, shortDescription: "Pending", visible: true,
                              kind: kind, wallet: wallet, mints: [mint])
            container.mainContext.insert(event)
            return event
        }
        for address in [alternate, stub.url] {
            guard case .change(let change) = try await MintConnections.prepare(url: address, wallet: wallet,
                in: container.mainContext, network: stub.network) else { return XCTFail("Expected a connection choice") }
            try change.apply(in: container.mainContext)
            for event in events { XCTAssertEqual(event.connectionSnapshot(for: mint).url, stub.url) }
        }
        let savedEvents = try ModelContext(container).fetch(FetchDescriptor<Event>())
        XCTAssertEqual(savedEvents.count, 3)
        for event in savedEvents { XCTAssertEqual(event.connectionURLs?[mint.mintID.uuidString], stub.url) }
    }

    func testRestoreCombinesRememberedAddressesWithManuallyAddedRows() {
        let first = URL(string: "https://current.example")!
        let second = URL(string: "https://previous.example")!
        let vm = RestoreViewModel()
        vm.rows = [MintRow(url: first), MintRow(url: second)]
        let added = vm.mergeBackup([MintConnection(url: first, alternateURLs: [second])])
        XCTAssertTrue(added.isEmpty)
        XCTAssertEqual(vm.rows.count, 1)
        XCTAssertTrue(vm.rows[0].recognizes(second))
        vm.addManually(second)
        XCTAssertEqual(vm.rows.count, 1)
    }
}
