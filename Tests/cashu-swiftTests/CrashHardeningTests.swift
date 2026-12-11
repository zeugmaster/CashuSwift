import XCTest
import SwiftCBOR
import secp256k1
@testable import CashuSwift

/// Untrusted tokens, payment requests and mint responses that used to trap the process.
/// Every case must now throw (or degrade) instead of crashing.
final class CrashHardeningTests: XCTestCase {
    typealias F = OnchainFixture
    private static let v0ID = "009a1f293253e41e"
    private static let mintURL = "https://mint.test"

    // MARK: - Builders

    private func base64URL(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
    }

    private func proof(_ amount: Int, _ i: Int = 0, keysetID: String = v0ID) -> CashuSwift.Proof {
        CashuSwift.Proof(keysetID: keysetID, amount: amount, secret: "secret-\(i)", C: F.point)
    }

    private func proofsJSON(_ amounts: [Int]) -> String {
        amounts.enumerated().map { i, amount in
            #"{"id":"\#(Self.v0ID)","amount":\#(amount),"secret":"s\#(i)","C":"\#(F.point)"}"#
        }.joined(separator: ",")
    }

    private func v3Token(_ amounts: [Int], mints: [String] = [mintURL]) -> String {
        let entries = mints.map { #"{"mint":"\#($0)","proofs":[\#(proofsJSON(amounts))]}"# }
        return "cashuA" + base64URL(Array(#"{"token":[\#(entries.joined(separator: ","))],"unit":"sat"}"#.utf8))
    }

    private func text(_ string: String) -> [UInt8] { [0x60 | UInt8(string.utf8.count)] + Array(string.utf8) } // < 24 bytes
    private func uint64(_ value: UInt64) -> [UInt8] { [0x1b] + (0..<8).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }

    /// A `cashuB` token whose proof amounts are written as raw CBOR integers.
    private func v4Token(_ amounts: [UInt64]) throws -> String {
        var proofs: [UInt8] = [0x80 | UInt8(amounts.count)]
        for (i, amount) in amounts.enumerated() {
            proofs += [0xa3] + text("a") + uint64(amount) + text("s") + text("s\(i)") + text("c") + [0x58, 33] + (try F.point.bytes)
        }
        let entry = [0xa2] + text("i") + [0x48] + (try Self.v0ID.bytes) + text("p") + proofs
        let token = [0xa3] + text("m") + text(Self.mintURL) + text("u") + text("sat") + text("t") + [0x81] + entry
        return "cashuB" + base64URL(token)
    }

    private func assertThrows(_ message: String = "", file: StaticString = #filePath, line: UInt = #line,
                              _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected an error. \(message)", file: file, line: line)
        } catch {}
    }

    private func stub(_ handler: @escaping (URLRequest) throws -> Data) throws -> (MintHTTPStub, URLSession) {
        let stub = try MintHTTPStub(handler: handler)
        addTeardownBlock { stub.remove() }
        let session = MintHTTPStub.session(marker: "hardening")
        addTeardownBlock { session.invalidateAndCancel() }
        return (stub, session)
    }

    // MARK: - Token and payment request amounts (findings 1-5)

    func testTokenDecodingRejectsOutOfRangeAmounts() throws {
        XCTAssertEqual(try v3Token([1, 2]).deserializeToken().totalAmount(), 3)
        XCTAssertEqual(try v4Token([1, 2]).deserializeToken().totalAmount(), 3)
        let cases: [(String, String)] = [
            ("V3 negative", v3Token([-1])),
            ("V3 zero", v3Token([0])),
            ("V3 total overflow", v3Token([1, Int.max])),
            ("V4 zero", try v4Token([0])),
            ("V4 above Int.max", try v4Token([1 << 63])),
            ("V4 total overflow", try v4Token([1 << 62, 1 << 62])),
        ]
        for (name, token) in cases {
            XCTAssertThrowsError(try token.deserializeToken(), name)
        }
    }

    func testV3TokenListingTheSameMintTwiceIsMerged() throws {
        let token = try v3Token([1, 2], mints: [Self.mintURL, Self.mintURL]).deserializeToken()
        XCTAssertEqual(token.proofsByMint.count, 1)
        XCTAssertEqual(token.totalAmount(), 6)
    }

    func testNegativeAmountsAreNotEncodedToV4() {
        // e.g. a token built from a NUT-18 payload, then serialized for storage
        let token = CashuSwift.Token(proofs: [Self.mintURL: [proof(-1)]], unit: "sat")
        XCTAssertThrowsError(try token.serialize(to: .V4))
    }

    func testPaymentRequestPayloadRejectsOutOfRangeAmounts() throws {
        func json(_ amounts: [Int]) -> String {
            #"{"mint":"\#(Self.mintURL)","unit":"sat","proofs":[\#(proofsJSON(amounts))]}"#
        }
        XCTAssertEqual(try CashuSwift.PaymentRequestPayload.from(jsonString: json([1, 2])).totalAmount(), 3)
        for amounts in [[-1], [0], [1, Int.max]] {
            XCTAssertThrowsError(try CashuSwift.PaymentRequestPayload.from(jsonString: json(amounts)), "\(amounts)")
            XCTAssertThrowsError(try JSONDecoder().decode(CashuSwift.PaymentRequestPayload.self, from: Data(json(amounts).utf8)))
        }
    }

    func testPaymentRequestAmountMustFitInt() throws {
        func request(_ amount: UInt64) -> String {
            "creqA" + base64URL([0xa2] + text("a") + uint64(amount) + text("u") + text("sat"))
        }
        XCTAssertEqual(try CashuSwift.PaymentRequest(encodedRequest: request(21)).amount, 21)
        XCTAssertThrowsError(try CashuSwift.PaymentRequest(encodedRequest: request(1 << 63)))
        let negative = CashuSwift.PaymentRequest(paymentId: nil, amount: -1, unit: "sat", singleUse: nil, mints: nil,
                                                 description: nil, transports: nil, lockingCondition: nil)
        XCTAssertThrowsError(try negative.serialize())
    }

    // MARK: - Hostile CBOR (finding 6)

    func testHostileCBORIsRejectedBeforeDecoding() {
        let mapKey: [UInt8] = [0xa4, 0, 0, 1, 0, 2, 0, 3, 0]
        let cases: [(String, [UInt8])] = [
            ("array length far beyond input", [0x9b, 0, 4, 0, 0, 0, 0, 0, 0]),
            ("map count beyond input", [0xbb, 0, 4, 0, 0, 0, 0, 0, 0]),
            ("byte string longer than input", [0x5a, 0xff, 0xff, 0xff, 0xff]),
            ("nesting deeper than 32", [UInt8](repeating: 0x81, count: 2000) + [0]),
            ("maps used as map keys", [0x98, 40] + Array(repeating: [0xa2] + mapKey + [0] + mapKey + [1], count: 40).joined()),
            ("reserved additional info", [0x1c]),
            ("indefinite integer", [0x1f]),
            ("stray break", [0xff]),
            ("unterminated indefinite array", [0x9f, 0x01]),
            ("indefinite string with a foreign chunk", [0x7f, 0x41, 0x00, 0xff]),
        ]
        for (name, bytes) in cases {
            XCTAssertThrowsError(try CBOR.decodeUntrusted(bytes), name)
            XCTAssertThrowsError(try ("cashuB" + base64URL(bytes)).deserializeToken(), name)
            XCTAssertThrowsError(try CashuSwift.PaymentRequest(encodedRequest: "creqA" + base64URL(bytes)), name)
        }
        XCTAssertThrowsError(try "cashuBmwAEAAAAAAAA".deserializeToken())
        XCTAssertThrowsError(try CashuSwift.PaymentRequest(encodedRequest: "creqAmwAEAAAAAAAA"))
    }

    func testUntrustedCBORStillDecodesWellFormedInput() throws {
        XCTAssertEqual(try CBOR.decodeUntrusted([0x9f, 0x01, 0x02, 0xff]), .array([.unsignedInt(1), .unsignedInt(2)]))
        XCTAssertEqual(try CBOR.decodeUntrusted([0xbf, 0x61, 0x61, 0x01, 0xff]), .map([.utf8String("a"): .unsignedInt(1)]))
        XCTAssertEqual(try CBOR.decodeUntrusted([0x7f, 0x61, 0x61, 0x61, 0x62, 0xff]), .utf8String("ab"))
        XCTAssertNotNil(try CBOR.decodeUntrusted([UInt8](repeating: 0x81, count: 32) + [0]))
    }

    // MARK: - Amount sums (finding 2)

    func testProofSumsSaturateOrThrow() {
        XCTAssertEqual([proof(1), proof(.max)].sum, .max)
        XCTAssertEqual([proof(-1), proof(.min)].sum, .min)
        XCTAssertThrowsError(try CashuSwift.sum([proof(1), proof(.max)]))
    }

    func testPrepareReceiveRejectsOverflowingTokenTotal() throws {
        // The keyset offers the attacker's amounts, so the token passes the keyset and DLEQ lookups.
        let keyset: CashuSwift.Keyset = try F.decode(["id": Self.v0ID, "unit": "sat", "active": true,
                                                    "keys": ["1": F.point, String(Int.max): F.point]])
        let mint = CashuSwift.Mint(url: URL(string: Self.mintURL)!, keysets: [keyset])
        let token = CashuSwift.Token(proofs: [Self.mintURL: [proof(1, 0), proof(.max, 1)]], unit: "sat")
        XCTAssertThrowsError(try CashuSwift.prepareReceive(token: token, of: mint, seed: nil, privateKey: nil))
    }

    // MARK: - Fees and quotes (findings 8, 9)

    func testMintSuppliedFeeRatesCannotOverflow() throws {
        let mint = try F.mint(url: URL(string: Self.mintURL)!, feePPK: .max)
        let proofs = try F.proofs([1, 2], mint: mint)
        XCTAssertEqual(try CashuSwift.calculateFee(for: [proofs[0]], of: mint), Int.max / 1000 + 1)
        XCTAssertThrowsError(try CashuSwift.calculateFee(for: proofs, of: mint))
        XCTAssertThrowsError(try CashuSwift.selectProofs(proofs, targetAmount: 1, mint: mint, unit: "sat", purpose: .swap))
        let negative = try F.mint(url: URL(string: Self.mintURL)!, feePPK: -1)
        XCTAssertThrowsError(try CashuSwift.calculateFee(for: F.proofs([1], mint: negative), of: negative))
    }

    func testQuoteTotalsUseCheckedArithmetic() throws {
        let bolt11 = CashuSwift.Bolt11.MeltQuote(quote: "q", amount: 1, unit: "sat", feeReserve: .max, state: nil, expiry: nil)
        XCTAssertThrowsError(try bolt11.requiredInputAmount(inputFee: 1))
        let bolt12 = CashuSwift.Bolt12.MeltQuote(quote: "q", amount: .max, unit: "sat", feeReserve: 1, state: nil, expiry: nil)
        XCTAssertThrowsError(try bolt12.requiredInputAmount(inputFee: 0))
        let generic: CashuSwift.Generic.MeltQuote = try F.decode(["quote": "q", "unit": "sat", "amount": 1, "fee_reserve": Int.max])
        XCTAssertThrowsError(try generic.requiredInputAmount(inputFee: 1))

        let mint = try F.mint(url: URL(string: Self.mintURL)!)
        let negative = CashuSwift.Bolt11.MeltQuote(quote: "q", amount: .min, unit: "sat", feeReserve: 0, state: nil, expiry: nil)
        XCTAssertThrowsError(try CashuSwift.generateBlankOutputs(quote: negative, proofs: F.proofs([4], mint: mint),
                                                                 mint: mint, unit: "sat"))
    }

    func testGenericQuoteNumbersOutsideIntRangeThrow() throws {
        let melt = [#"{"quote":"q","unit":"sat","amount":1e19}"#,
                    #"{"quote":"q","unit":"sat","amount":1,"fee_reserve":-1e300}"#,
                    #"{"quote":"q","unit":"sat","amount":1,"expiry":1e19}"#]
        for json in melt {
            XCTAssertThrowsError(try JSONDecoder().decode(CashuSwift.Generic.MeltQuote.self, from: Data(json.utf8)), json)
        }
        XCTAssertThrowsError(try JSONDecoder().decode(CashuSwift.Generic.MintQuote.self,
                                                      from: Data(#"{"quote":"q","request":"r","unit":"sat","amount":1e19}"#.utf8)))
        let fractional = try JSONDecoder().decode(CashuSwift.Generic.MeltQuote.self,
                                                  from: Data(#"{"quote":"q","unit":"sat","amount":2.5}"#.utf8))
        XCTAssertEqual(fractional.amount, 2)
    }

    func testBolt11FallbackAmountParsingDoesNotTrap() throws {
        XCTAssertEqual(try CashuSwift.Bolt11.satAmount(from: "lnbc2500u1qqqq"), 250_000)
        for invoice in ["lnbcinf1qqqq", "lnbcnan1qqqq", "lnbc99999999999999999999991qqqq", "lnbc" + String(repeating: "9", count: 400) + "1qqqq"] {
            XCTAssertThrowsError(try CashuSwift.Bolt11.satAmount(from: invoice), invoice)
        }
    }

    // MARK: - Keyset loading (findings 7, 10, 11)

    func testKeysetLoadingRejectsMissingOrInconsistentKeys() async throws {
        let valid = try F.json(F.mint(url: URL(string: Self.mintURL)!).keysets[0])
        let keys = ["1": F.point]
        let badAmountID = try CashuSwift.Keyset.calculateHexKeysetIDv2(keyset: ["-1": F.point], unit: "sat", inputFeePPK: 0, finalExpiry: nil)
        let negativeFeeID = try CashuSwift.Keyset.calculateHexKeysetIDv2(keyset: keys, unit: "sat", inputFeePPK: -1, finalExpiry: nil)
        let cases: [(String, [String: Any], [[String: Any]])] = [
            ("empty keys response", valid, []),
            ("non-hex id", ["id": "00zzzzzzzzzzzzzz", "unit": "sat", "active": true],
             [["id": "00zzzzzzzzzzzzzz", "unit": "sat", "keys": keys]]),
            ("id does not match keys", ["id": Self.v0ID, "unit": "sat", "active": true],
             [["id": Self.v0ID, "unit": "sat", "keys": keys]]),
            ("non-positive amount", ["id": badAmountID, "unit": "sat", "active": true],
             [["id": badAmountID, "unit": "sat", "keys": ["-1": F.point]]]),
            ("negative fee rate", ["id": negativeFeeID, "unit": "sat", "active": true, "input_fee_ppk": -1],
             [["id": negativeFeeID, "unit": "sat", "keys": keys]]),
        ]
        for (name, listed, served) in cases {
            let (stub, session) = try stub { request in
                try JSONSerialization.data(withJSONObject: ["keysets": request.url?.path == "/v1/keysets" ? [listed] : served])
            }
            await assertThrows(name) { _ = try await CashuSwift.loadMint(url: stub.url, session: session) }
            await assertThrows(name) {
                _ = try await CashuSwift.updatedKeysetsForMint(CashuSwift.Mint(url: stub.url, keysets: []), session: session)
            }
        }
    }

    func testInvalidKeysetIsSkippedWhenOthersAreValid() async throws {
        let valid = try F.json(F.mint(url: URL(string: Self.mintURL)!).keysets[0])
        let validID = try XCTUnwrap(valid["id"] as? String)
        let bad: [String: Any] = ["id": Self.v0ID, "unit": "sat", "active": true, "keys": ["1": F.point]]
        let (stub, session) = try stub { request in
            let path = request.url?.path ?? ""
            let body = path == "/v1/keysets" ? [valid, bad] : (path.hasSuffix(validID) ? [valid] : [bad])
            return try JSONSerialization.data(withJSONObject: ["keysets": body])
        }
        let mint = try await CashuSwift.loadMint(url: stub.url, session: session)
        XCTAssertEqual(mint.keysets.map(\.keysetID), [validID])
        let updated = try await CashuSwift.updatedKeysetsForMint(CashuSwift.Mint(url: stub.url, keysets: []), session: session)
        XCTAssertEqual(updated.map(\.keysetID), [validID])
    }

    func testKeysetLoadingAcceptsNutshellMaxOrderKey() async throws {
        let keys = ["1": F.point, "9223372036854775808": F.point]
        let id = try CashuSwift.Keyset.calculateHexKeysetIDv2(keyset: keys, unit: "sat", inputFeePPK: 0, finalExpiry: nil)
        let (stub, session) = try stub { request in
            try JSONSerialization.data(withJSONObject: ["keysets": [["id": id, "unit": "sat", "active": true, "keys": keys]]])
        }
        let mint = try await CashuSwift.loadMint(url: stub.url, session: session)
        XCTAssertEqual(mint.keysets.first?.keys.count, 2)
    }

    func testDerivationCounterIsNotTakenFromTheMint() async throws {
        var listed = try F.json(F.mint(url: URL(string: Self.mintURL)!).keysets[0])
        let served = listed
        listed["derivationCounter"] = 1 << 40
        let (stub, session) = try stub { request in
            try JSONSerialization.data(withJSONObject: ["keysets": [request.url?.path == "/v1/keysets" ? listed : served]])
        }
        let mint = try await CashuSwift.loadMint(url: stub.url, session: session)
        XCTAssertEqual(mint.keysets.map(\.derivationCounter), [0])
    }

    func testDeterministicDerivationRejectsBadKeysetIDsAndCounters() throws {
        let v1ID = try F.mint(url: URL(string: Self.mintURL)!).keysets[0].keysetID
        let cases: [(String, String, Int, Int)] = [
            ("non-hex v0 id", "00zzzzzzzzzzzzzz", 0, 1),
            ("non-base64 id", "02-not-base64", 0, 1),
            ("v0 counter past 2^31", Self.v0ID, 1 << 31, 1),
            ("negative counter", Self.v0ID, -1, 1),
            ("counter overflow", v1ID, .max, 2),
        ]
        for (name, id, counter, count) in cases {
            XCTAssertThrowsError(try CashuSwift.Crypto.generateOutputs(amounts: Array(repeating: 1, count: count), keysetID: id,
                                                                       deterministicFactors: (F.seed, counter)), name)
        }
    }

    // MARK: - Response shapes (finding 12)

    func testCheckStateRequiresOneStatePerProof() async throws {
        let (stub, session) = try stub { request in
            let ys = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: [String]])["Ys"] ?? []
            return try JSONSerialization.data(withJSONObject: ["states": ys.dropLast().map { ["Y": $0, "state": "SPENT"] }])
        }
        let mint = try F.mint(url: stub.url)
        let proofs = try F.proofs([1, 2], mint: mint)
        await assertThrows { _ = try await CashuSwift.check(proofs, mint: mint, session: session) }
        await assertThrows { _ = try await CashuSwift.check(proofs, url: stub.url, session: session) }
    }

    func testMintRejectsSignaturesForOtherAmounts() async throws {
        let (stub, session) = try stub { request in
            let outputs = try JSONDecoder().decode(CashuSwift.StandardMintExecutionBody.self, from: XCTUnwrap(request.httpBody)).outputs
            return try JSONEncoder().encode(["signatures": F.promises(outputs, amounts: outputs.map { $0.amount * 2 })])
        }
        let quote = CashuSwift.Bolt11.MintQuote(quote: "q", request: "lnbc1", amount: 2, unit: "sat", state: .paid, expiry: nil)
        await assertThrows {
            _ = try await CashuSwift.Bolt11.mint(quote: quote, from: F.mint(url: stub.url), seed: nil, session: session)
        }
    }

    func testRestorePairsSignaturesWithTheOutputsTheMintNames() async throws {
        var calls = 0
        var dropOne = false
        let (stub, session) = try stub { request in
            calls += 1
            let outputs = try JSONDecoder().decode(CashuSwift.RestoreRequest.self, from: XCTUnwrap(request.httpBody)).outputs
            guard calls == 1 else { return Data(#"{"outputs":[],"signatures":[]}"#.utf8) }
            let returned = Array(outputs.reversed())
            let signatures = try F.promises(returned)
            return try JSONEncoder().encode(CashuSwift.RestoreResponse(outputs: returned,
                                                                       signatures: dropOne ? Array(signatures.dropLast()) : signatures))
        }
        let mint = try F.mint(url: stub.url)
        // The test mint's key is 1, so a correctly paired proof unblinds to hash_to_curve(secret).
        let restored = try await CashuSwift.restoreForKeyset(mint: mint, keyset: mint.keysets[0], with: F.seed,
                                                             batchSize: 3, session: session).proofs
        XCTAssertEqual(restored.count, 3)
        for proof in restored {
            XCTAssertEqual(proof.C, try CashuSwift.Crypto.secureHashToCurve(message: proof.secret).stringRepresentation)
        }
        calls = 0
        dropOne = true
        await assertThrows {
            _ = try await CashuSwift.restoreForKeyset(mint: mint, keyset: mint.keysets[0], with: F.seed, batchSize: 3, session: session)
        }
    }

    // MARK: - DLEQ scalars (finding 13)

    func testShortDLEQScalarsFailVerification() throws {
        let mint = try F.mint(url: URL(string: Self.mintURL)!)
        let full = String(repeating: "11", count: 32)
        for (e, s, r) in [("01", full, full), (full, "01", full), (full, full, "01")] {
            let proof = CashuSwift.Proof(keysetID: mint.keysets[0].keysetID, amount: 1, secret: "s", C: F.point,
                                         dleq: CashuSwift.DLEQ(e: e, s: s, r: r))
            XCTAssertEqual(try CashuSwift.Crypto.checkDLEQ(for: [proof], with: mint), .fail)
        }
    }

    // MARK: - Proof selection and planning (finding 14)

    func testDirectSendSelectionStaysBoundedForLargeWallets() throws {
        // 3 proofs of every power of two up to 2^20: the exact-subset table would grow to ~1M entries.
        let keyset: CashuSwift.Keyset = try F.decode(["id": Self.v0ID, "unit": "sat", "active": true])
        let mint = CashuSwift.Mint(url: URL(string: Self.mintURL)!, keysets: [keyset])
        let proofs = (0...20).flatMap { j in (0..<3).map { k in proof(1 << j, j * 3 + k) } }
        let target = (1 << 20) + 12_345
        let result = try CashuSwift.selectProofs(proofs, targetAmount: target, mint: mint, unit: "sat",
                                                 purpose: .tokenTransferUnlocked)
        XCTAssertEqual(result.kind, .directToken)
        XCTAssertEqual(result.selected.sum, target)
        XCTAssertEqual(result.selected.count, target.nonzeroBitCount)
    }

    func testPowersOfTwoStopsBeforeWrapping() {
        XCTAssertEqual(CashuSwift.powersOfTwo(upTo: .max).count, 63)
    }
}
