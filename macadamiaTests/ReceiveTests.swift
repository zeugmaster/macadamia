import XCTest
import SwiftData
import CashuSwift
@testable import macadamia

@MainActor
final class ReceiveTests: XCTestCase {
    private let keysetID = "0011223344556677"
    private let point = "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"

    /// Two receives in flight at once (e.g. two Nostr DMs, or a DM and a manual redeem) must
    /// not derive the same outputs; the mint would reject the second with 11008.
    func testOverlappingReceivesReserveDistinctCounters() async throws {
        let stub = try MintHTTPStub { request in
            XCTAssertEqual(request.url?.path, "/v1/swap")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            let outputs = try XCTUnwrap(body["outputs"] as? [[String: Any]])
            let signatures = outputs.map { ["id": $0["id"]!, "amount": $0["amount"]!, "C_": $0["B_"]!] }
            return try JSONSerialization.data(withJSONObject: ["signatures": signatures])
        }
        defer { stub.remove() }

        let container = try ModelContainer(for: Wallet.self, Mint.self, Proof.self, Event.self, NostrKeypair.self, NostrMessage.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let wallet = Wallet(mnemonic: "test", seed: String(repeating: "ab", count: 32))
        let keys = Dictionary(uniqueKeysWithValues: (0...10).map { (String(1 << $0), point) })
        let data = try JSONSerialization.data(withJSONObject: ["id": keysetID, "unit": "sat", "active": true, "keys": keys,
                                                             "input_fee_ppk": 0, "derivationCounter": 7])
        let mint = Mint(url: stub.url, keysets: [try JSONDecoder().decode(CashuSwift.Keyset.self, from: data)])
        mint.wallet = wallet
        context.insert(wallet)
        context.insert(mint)
        try context.save()

        func token(_ amount: Int, secret: String) -> CashuSwift.Token {
            CashuSwift.Token(proofs: [stub.url.absoluteString: [CashuSwift.Proof(keysetID: keysetID, amount: amount,
                                                                                    secret: secret, C: point)]],
                             unit: "sat", memo: nil)
        }
        let network = stub.network
        let first = Task { try await AppSchemaV1.receive(token: token(8, secret: "a"), mint: mint, wallet: wallet,
                                                         modelContext: context, network: network) }
        let second = Task { try await AppSchemaV1.receive(token: token(4, secret: "b"), mint: mint, wallet: wallet,
                                                          modelContext: context, network: network) }
        _ = try await first.value
        _ = try await second.value

        let blinded = try stub.requests.flatMap { request -> [String] in
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            return try XCTUnwrap(body["outputs"] as? [[String: Any]]).compactMap { $0["B_"] as? String }
        }
        XCTAssertEqual(blinded.count, 2)
        XCTAssertEqual(Set(blinded).count, blinded.count, "Overlapping receives reused a derivation index")
        XCTAssertEqual(mint.keysets[0].derivationCounter, 9)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Event>()).count, 2)
    }
}
