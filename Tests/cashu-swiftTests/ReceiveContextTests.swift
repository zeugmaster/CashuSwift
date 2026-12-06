import XCTest
@testable import CashuSwift

final class ReceiveContextTests: XCTestCase {
    typealias F = OnchainFixture

    func testPrepareReservesCountersBeforeContactingTheMint() async throws {
        let stub = try MintHTTPStub { request in
            let body = try JSONDecoder().decode(CashuSwift.SwapRequest.self, from: XCTUnwrap(request.httpBody))
            return try JSONEncoder().encode(CashuSwift.SwapResponse(signatures: F.promises(body.outputs)))
        }
        defer { stub.remove() }
        var mint = try F.mint(url: stub.url)
        let token = CashuSwift.Token(proofs: [mint.url.absoluteString: try F.proofs([8, 4], mint: mint)],
                                     unit: "sat", memo: nil)

        let first = try CashuSwift.prepareReceive(token: token, of: mint, seed: F.seed, privateKey: nil)
        XCTAssertTrue(stub.requests.isEmpty)
        XCTAssertEqual(first.counterIncrease.increase, 2)
        XCTAssertEqual(first.counterIncrease.keysetID, mint.keysets[0].keysetID)

        // A receive prepared after the first one's counters are reserved gets fresh outputs.
        mint.keysets[0].derivationCounter += first.counterIncrease.increase
        let second = try CashuSwift.prepareReceive(token: token, of: mint, seed: F.seed, privateKey: nil)
        XCTAssertTrue(Set(first.outputs.map(\.B_)).isDisjoint(with: second.outputs.map(\.B_)))

        let session = MintHTTPStub.session(marker: "receive")
        defer { session.invalidateAndCancel() }
        let result = try await CashuSwift.receive(context: first, session: session)
        XCTAssertEqual(result.proofs.map(\.amount).sorted(), [4, 8])
        XCTAssertEqual(stub.requests.map { $0.url!.path }, ["/v1/swap"])
        XCTAssertTrue(stub.requests.allSatisfy { $0.value(forHTTPHeaderField: "X-Test-Session") == "receive" })
    }

    func testUnseededReceiveReservesNoCounters() throws {
        let mint = try F.mint(url: URL(string: "https://unused.invalid")!)
        let token = CashuSwift.Token(proofs: [mint.url.absoluteString: try F.proofs([8], mint: mint)],
                                     unit: "sat", memo: nil)
        let context = try CashuSwift.prepareReceive(token: token, of: mint, seed: nil, privateKey: nil)
        XCTAssertEqual(context.counterIncrease.increase, 0)
    }

    func testTruncatedSwapResponseThrows() async throws {
        let stub = try MintHTTPStub { request in
            let body = try JSONDecoder().decode(CashuSwift.SwapRequest.self, from: XCTUnwrap(request.httpBody))
            return try JSONEncoder().encode(CashuSwift.SwapResponse(signatures: F.promises(Array(body.outputs.prefix(1)))))
        }
        defer { stub.remove() }
        let mint = try F.mint(url: stub.url)
        let token = CashuSwift.Token(proofs: [mint.url.absoluteString: try F.proofs([8, 4], mint: mint)],
                                     unit: "sat", memo: nil)
        let session = MintHTTPStub.session(marker: "truncated")
        defer { session.invalidateAndCancel() }
        do {
            _ = try await CashuSwift.receive(token: token, of: mint, seed: F.seed, privateKey: nil, session: session)
            XCTFail("expected a throw")
        } catch CashuError.cryptoError { }
    }

    func testMintErrorsMapByCodeNotSubstring() {
        func error(_ json: String) -> CashuError? { Network.parse(Data(json.utf8)) as? CashuError }
        XCTAssertEqual(error(#"{"code":11008,"detail":"Duplicate outputs"}"#), .duplicateOutputs)
        XCTAssertEqual(error(#"{"code":11002,"detail":"Proofs are pending"}"#), .proofsPending)
        XCTAssertEqual(error(#"{"code":11003,"detail":"Outputs already signed"}"#), .blindedMessageAlreadySigned)
        XCTAssertEqual(error(#"{"code":11005,"detail":"Transaction is not balanced"}"#), .transactionUnbalanced)
        XCTAssertEqual(error(#"{"code":12001,"detail":"Keyset is not known"}"#), .keysetUnknown)
        XCTAssertEqual(error(#"{"code":2001,"detail":"quote not paid"}"#), .quoteNotPaid)
        guard case .unknownError(let detail) = error(#"{"code":99999,"detail":"Something new"}"#) else {
            return XCTFail("unknown codes should map to unknownError")
        }
        XCTAssertEqual(detail, "Something new")
        guard case .unknownError(let raw) = error("<html>bad gateway</html>") else {
            return XCTFail("non-JSON bodies should map to unknownError")
        }
        XCTAssertEqual(raw, "<html>bad gateway</html>")
    }
}
