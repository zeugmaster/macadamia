import BIP39
@testable import macadamia
import XCTest
import CashuSwift
import SwiftData
import UIKit

/// Inputs that used to trap the app. Each test passing means the input is handled without a crash.
final class CrashHardeningTests: XCTestCase {

    func testSaturatingArithmetic() {
        XCTAssertEqual(Int.max.saturatingAdd(1), .max)
        XCTAssertEqual(Int.min.saturatingAdd(-1), .min)
        XCTAssertEqual(Int.min.saturatingSubtract(1), .min)
        XCTAssertEqual(0.saturatingSubtract(.min), .max)
        XCTAssertEqual(Int.max.saturatingMultiply(1000), .max)
        XCTAssertEqual((-3).saturatingMultiply(.max), .min)
        XCTAssertEqual(Int(saturating: .infinity), .max)
        XCTAssertEqual(Int(saturating: -1e30), .min)
        XCTAssertEqual(Int(saturating: .nan), 0)
        XCTAssertEqual(Int(saturating: 2.7), 2)
        XCTAssertEqual([Int.max, 1, 1].saturatingSum { $0 }, .max)
    }

    func testTokenSumSaturates() {
        let proofs = [Int.max, 1].map { CashuSwift.Proof(keysetID: "009a1f293253e41e", amount: $0, secret: "s\($0)", C: "c") }
        let token = CashuSwift.Token(proofs: ["https://mint.example.com": proofs], unit: "sat")
        XCTAssertEqual(token.sum(), .max)
    }

    @MainActor
    func testSelectionScalesWithLargeBalancesAndAbsurdFees() throws {
        let container = try ModelContainer(for: Schema([Proof.self, Mint.self, Wallet.self]),
                                           configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let context = container.mainContext
        let mnemonic = Mnemonic()
        let wallet = Wallet(mnemonic: mnemonic.phrase.joined(separator: " "), seed: String(bytes: mnemonic.seed))
        context.insert(wallet)
        let keyset = try JSONDecoder().decode(CashuSwift.Keyset.self, from: Data("""
            {"id":"00ks0","unit":"sat","active":true,"keys":{},"input_fee_ppk":0}
            """.utf8))
        let mint = Mint(url: URL(string: "https://mint.example.com")!, keysets: [keyset])
        mint.wallet = wallet
        context.insert(mint)
        // The old subset-sum table allocated one entry per sat of balance: 2^41 entries here.
        let proofs = [1 << 40, 1 << 41, 1].enumerated().map { index, amount in
            Proof(keysetID: "00ks0", C: "C\(index)", secret: "s\(index)", unit: .sat, inputFeePPK: 0,
                  state: .valid, amount: amount, mint: mint, wallet: wallet)
        }
        mint.proofs = proofs
        proofs.forEach { context.insert($0) }

        let selection = try XCTUnwrap(mint.select(amount: (1 << 40) + 1, unit: .sat))
        XCTAssertEqual(selection.selected.sum, (1 << 40) + 1)
        XCTAssertNil(mint.select(amount: .max, unit: .sat))

        let feeProofs = [Int.max, Int.max].enumerated().map { index, fee in
            Proof(keysetID: "00ks0", C: "F\(index)", secret: "f\(index)", unit: .sat, inputFeePPK: fee,
                  state: .valid, amount: 1, mint: mint, wallet: wallet)
        }
        XCTAssertEqual(feeProofs.inputFee, Int.max / 1000)
    }

    func testKeysetCollisionsToleratesKeysetIDsWithoutNumericalForm() throws {
        let keyset = try JSONDecoder().decode(CashuSwift.Keyset.self, from: Data("""
            {"id":"zz","unit":"sat","active":true,"keys":{},"input_fee_ppk":0}
            """.utf8))
        let existing = Mint(url: URL(string: "https://a.example.com")!, keysets: [keyset])
        let incoming = CashuSwift.Mint(url: URL(string: "https://b.example.com")!, keysets: [keyset])
        XCTAssertEqual([existing].keysetCollisions(with: incoming)?.count, 1, "identical ids still collide")
    }

    func testBIP321QueryPairWithoutKey() {
        XCTAssertNotNil(BIP321.parse("bitcoin:?="))
        XCTAssertNotNil(BIP321.parse("bitcoin:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq?=&amount=1"))
    }

    func testNUT26RejectsMalformedInput() throws {
        XCTAssertThrowsError(try NUT26.bech32mDecode("ü1qqqqqqqq"))
        XCTAssertThrowsError(try NUT26.bech32mDecode("1qqqqqqqq"))
        let negative = CashuSwift.PaymentRequest(paymentId: nil, amount: -1, unit: "sat", singleUse: nil, mints: nil,
                                                 description: nil, transports: nil, lockingCondition: nil)
        XCTAssertThrowsError(try NUT26.encode(negative))
        let oversized = CashuSwift.PaymentRequest(paymentId: nil, amount: 1, unit: "sat", singleUse: nil, mints: nil,
                                                  description: String(repeating: "x", count: 70_000),
                                                  transports: nil, lockingCondition: nil)
        XCTAssertThrowsError(try NUT26.encode(oversized), "a field longer than the 2-byte length must fail, not trap")
    }

    func testRemoteImagesAreDownsampled() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let png = UIGraphicsImageRenderer(size: CGSize(width: 4096, height: 8), format: format).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4096, height: 8))
        }
        let image = try XCTUnwrap(UIImage(downsampling: png))
        XCTAssertEqual(image.cgImage?.width, 2048)
        XCTAssertNil(UIImage(downsampling: Data("not an image".utf8)))
    }
}
