import XCTest
import SwiftData
import Network
import CashuSwift
@testable import macadamia

@MainActor
final class SendRecoveryTests: XCTestCase {
    private func wallet(at url: URL) throws -> (ModelContainer, Wallet, Mint, Proof) {
        let container = try ModelContainer(for: Wallet.self, Mint.self, Proof.self, Event.self, NostrKeypair.self, NostrMessage.self,
                                          configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let wallet = Wallet(mnemonic: "test", seed: String(repeating: "ab", count: 32))
        let keys = Dictionary(uniqueKeysWithValues: (0...10).map { (String(1 << $0), "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798") })
        let id = "0011223344556677"
        let data = try JSONSerialization.data(withJSONObject: ["id": id, "unit": "sat", "active": true, "keys": keys,
                                                             "input_fee_ppk": 0, "derivationCounter": 7])
        let keyset = try JSONDecoder().decode(CashuSwift.Keyset.self, from: data)
        let mint = Mint(url: url, keysets: [keyset])
        mint.wallet = wallet
        container.mainContext.insert(wallet)
        container.mainContext.insert(mint)
        let proof = try XCTUnwrap(mint.addProofs([CashuSwift.Proof(keysetID: id, amount: 8, secret: "input", C: keys["8"]!)],
            to: container.mainContext, increaseDerivationCounter: false).first)
        try container.mainContext.save()
        return (container, wallet, mint, proof)
    }

    func testAmbiguousSendKeepsReservationAndRecoversWithoutSecondSwap() async throws {
        let stub = try MintHTTPStub { request in
            if request.url?.path == "/v1/swap" { throw URLError(.timedOut) }
            XCTAssertEqual(request.url?.path, "/v1/restore")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            let outputs = try XCTUnwrap(body["outputs"] as? [[String: Any]])
            let signatures = outputs.map { ["id": $0["id"]!, "amount": $0["amount"]!, "C_": $0["B_"]!] }
            return try JSONSerialization.data(withJSONObject: ["outputs": outputs, "signatures": signatures])
        }
        defer { stub.remove() }
        let (container, wallet, mint, proof) = try wallet(at: stub.url)
        do {
            _ = try await AppSchemaV1.createToken(mint: mint, activeWallet: wallet, amount: 3, unit: .sat,
                memo: "test", modelContext: container.mainContext, lockingKey: nil, network: await stub.network)
            XCTFail("Expected pending send")
        } catch { XCTAssertTrue(error is AppSchemaV1.SendError) }
        let event = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<Event>()).first)
        XCTAssertNotNil(event.sendContextData)
        XCTAssertNil(event.token)
        XCTAssertEqual(proof.state, .pending)
        let counter = mint.keysets[0].derivationCounter
        XCTAssertEqual(counter, 13, "7 + send [1, 2] + change [1, 1, 1, 2]")
        // Recovery must honor the saved send's original endpoint after a connection change.
        let alternate = URL(string: "https://new-address.invalid")!
        mint.alternateURLs = [alternate]
        try MintConnections.Change(mint: mint, address: alternate, keysets: nil).apply(in: container.mainContext)
        let token = try await AppSchemaV1.recoverSend(event: event, modelContext: container.mainContext, network: await stub.network)
        XCTAssertEqual(token.sum(), 3)
        XCTAssertNil(event.sendContextData)
        XCTAssertEqual(proof.state, .spent)
        XCTAssertEqual(mint.balance(for: .sat), 5)
        XCTAssertEqual(mint.keysets[0].derivationCounter, counter)
        XCTAssertEqual(stub.requests.map { $0.url!.path }, ["/v1/swap", "/v1/restore"])
    }

    nonisolated private static func checkstate(_ request: URLRequest, state: String) throws -> Data {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let ys = try XCTUnwrap(body["Ys"] as? [String])
        return try JSONSerialization.data(withJSONObject: ["states": ys.map { ["Y": $0, "state": state] }])
    }

    func testMintRejectionReleasesInputsImmediately() async throws {
        let stub = try MintHTTPStub { request in
            switch request.url?.path {
            case "/v1/swap": return Data(#"{"detail":"Transaction is not balanced.","code":11002}"#.utf8)
            case "/v1/checkstate": return try Self.checkstate(request, state: "UNSPENT")
            default: XCTFail("Unexpected request \(request.url!)"); throw URLError(.badURL)
            }
        }
        defer { stub.remove() }
        let (container, wallet, mint, proof) = try wallet(at: stub.url)
        do {
            _ = try await AppSchemaV1.createToken(mint: mint, activeWallet: wallet, amount: 3, unit: .sat,
                memo: "", modelContext: container.mainContext, lockingKey: nil, network: await stub.network)
            XCTFail("Expected the mint's rejection")
        } catch { XCTAssertFalse(error is AppSchemaV1.SendError, "a refused swap is not ambiguous: \(error)") }
        XCTAssertEqual(proof.state, .valid)
        let event = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<Event>()).first)
        XCTAssertNil(event.sendContextData)
        XCTAssertFalse(event.visible)
        XCTAssertTrue(event.proofs?.isEmpty ?? true)
        XCTAssertEqual(mint.balance(for: .sat), 8)
    }

    func testRecoveryReleasesInputsOnlyOnceNoRequestCanStillArrive() async throws {
        let stub = try MintHTTPStub { request in
            switch request.url?.path {
            case "/v1/swap": throw URLError(.timedOut)
            case "/v1/restore": return Data(#"{"outputs":[],"signatures":[]}"#.utf8)
            case "/v1/checkstate": return try Self.checkstate(request, state: "UNSPENT")
            default: XCTFail("Unexpected request \(request.url!)"); throw URLError(.badURL)
            }
        }
        defer { stub.remove() }
        let (container, wallet, mint, proof) = try wallet(at: stub.url)
        let network = stub.network
        do {
            _ = try await AppSchemaV1.createToken(mint: mint, activeWallet: wallet, amount: 3, unit: .sat,
                memo: "", modelContext: container.mainContext, lockingKey: nil, network: network)
            XCTFail("Expected pending send")
        } catch { XCTAssertEqual(error as? AppSchemaV1.SendError, .pending) }
        let event = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<Event>()).first)
        do {
            _ = try await AppSchemaV1.recoverSend(event: event, modelContext: container.mainContext, network: network)
            XCTFail("A recent send may still reach the mint")
        } catch { XCTAssertEqual(error as? AppSchemaV1.SendError, .notYet) }
        XCTAssertEqual(proof.state, .pending)
        XCTAssertNotNil(event.sendContextData)

        event.date = Date().addingTimeInterval(-NetworkController.requestLifetime - 1)
        do {
            _ = try await AppSchemaV1.recoverSend(event: event, modelContext: container.mainContext, network: network)
            XCTFail("Expected release")
        } catch { XCTAssertEqual(error as? AppSchemaV1.SendError, .released) }
        XCTAssertEqual(proof.state, .valid)
        XCTAssertNil(event.sendContextData)
        XCTAssertFalse(event.visible)
        XCTAssertEqual(mint.balance(for: .sat), 8)
    }

    func testTokensNameAPublicAddressWhenConnectingThroughOnion() async throws {
        let onion = URL(string: "http://" + String(repeating: "b", count: 56) + ".onion")!
        let publicAddress = URL(string: "https://public.invalid")!
        let (container, wallet, mint, _) = try wallet(at: onion)
        mint.alternateURLs = [publicAddress]
        XCTAssertEqual(mint.publicURL, publicAddress)
        let token = try await AppSchemaV1.createToken(mint: mint, activeWallet: wallet, amount: 8, unit: .sat,
            memo: "", modelContext: container.mainContext, lockingKey: nil)
        XCTAssertEqual(Array(token.proofsByMint.keys), [publicAddress.absoluteString])
        mint.alternateURLs = nil
        XCTAssertEqual(mint.publicURL, onion, "an onion-only mint has no other address to name")
    }

    func testAddressSwitchDuringBootstrapKeepsSendOnOriginalEndpoint() async throws {
        let stub = try MintHTTPStub { _ in throw URLError(.timedOut) }
        let alternate = try MintHTTPStub { _ in XCTFail("In-flight send switched address"); throw URLError(.badURL) }
        defer { stub.remove(); alternate.remove() }
        let (container, wallet, mint, _) = try wallet(at: stub.url)
        mint.alternateURLs = [alternate.url]
        let network = stub.network
        network.setTorOnly(true)
        network.torEndpoint = {
            try MintConnections.Change(mint: mint, address: alternate.url, keysets: nil).apply(in: container.mainContext)
            return .hostPort(host: "127.0.0.1", port: 1)
        }
        do {
            _ = try await AppSchemaV1.createToken(mint: mint, activeWallet: wallet, amount: 3, unit: .sat,
                memo: "", modelContext: container.mainContext, lockingKey: nil, network: network)
            XCTFail("Expected ambiguous send")
        } catch { XCTAssertTrue(error is AppSchemaV1.SendError) }
        XCTAssertEqual(mint.url, alternate.url)
        XCTAssertEqual(stub.requests.count, 1)
        XCTAssertTrue(alternate.requests.isEmpty)
        let event = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<Event>()).first)
        let context = try JSONDecoder().decode(CashuSwift.SendContext.self, from: XCTUnwrap(event.sendContextData))
        XCTAssertEqual(context.mintURL, stub.url)
    }

    func testSwapChangeRefillsDenominationsForLaterOfflineSends() async throws {
        let stub = try MintHTTPStub { request in
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            let outputs = try XCTUnwrap(body["outputs"] as? [[String: Any]])
            let signatures = outputs.map { ["id": $0["id"]!, "amount": $0["amount"]!, "C_": $0["B_"]!] }
            return try JSONSerialization.data(withJSONObject: ["signatures": signatures])
        }
        defer { stub.remove() }
        let (container, wallet, mint, _) = try wallet(at: stub.url)
        let token = try await AppSchemaV1.createToken(mint: mint, activeWallet: wallet, amount: 3, unit: .sat,
            memo: "", modelContext: container.mainContext, lockingKey: nil, network: await stub.network)
        XCTAssertEqual(token.sum(), 3)
        let kept = (mint.proofs ?? []).filter { $0.state == .valid }
        XCTAssertEqual(kept.map(\.amount).sorted(), [1, 1, 1, 2], "base-2 change would be [1, 4]")
        for amount in 1...5 {
            XCTAssertTrue(CashuSwift.canSendOffline(kept, amount: amount, mint: mint, unit: "sat"), "\(amount)")
        }
    }

    func testExactTokenIsOfflineEvenWhenTorOnlyCannotConnect() async throws {
        let (container, wallet, mint, proof) = try wallet(at: URL(string: "https://offline.invalid")!)
        let network = NetworkController.shared
        let original = network.torOnly
        let endpoint = network.torEndpoint
        network.setTorOnly(true)
        network.torEndpoint = { XCTFail("Offline send must not start Tor"); throw NetworkController.Error.unavailable }
        defer { network.torEndpoint = endpoint; network.setTorOnly(original) }
        let token = try await AppSchemaV1.createToken(mint: mint, activeWallet: wallet, amount: 8, unit: .sat,
            memo: "", modelContext: container.mainContext, lockingKey: nil)
        XCTAssertEqual(token.sum(), 8)
        XCTAssertEqual(proof.state, .pending)
        XCTAssertEqual(mint.keysets[0].derivationCounter, 7)
    }
}
