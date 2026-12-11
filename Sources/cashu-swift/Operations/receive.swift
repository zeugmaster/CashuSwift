import Foundation
import secp256k1
import OSLog

fileprivate let logger = Logger.init(subsystem: "CashuSwift", category: "wallet")

extension CashuSwift {
    
    /// Receives a Cashu token by swapping its proofs with the mint.
    ///
    /// This function allows a wallet to receive a token by swapping its inputs with the provided mint, thus finalizing the ecash transfer.
    ///
    /// - Parameters:
    ///   - token: A Cashu token to receive
    ///   - mint: The mint to receive with via swap operation (must be same as in token)
    ///   - seed: Optional seed for deterministic secret generation
    ///   - privateKey: Optional hex string of 32-byte Schnorr private key for unlocking P2PK-locked tokens
    ///   - preferredReturnDistribution: Optional denomination split for the received
    ///     proofs, e.g. from `preferredDistribution(forAmount:retained:…)` to move the
    ///     wallet toward its offline-send denomination target. Must sum to the received
    ///     amount net of input fees, or `preferredDistributionMismatch` is thrown.
    ///
    /// - Returns: A `ReceiveResult` containing the received proofs and DLEQ verification results
    /// - Throws: An error if the receive operation fails
    public static func receive(token: Token,
                               of mint: Mint,
                               seed: String?,
                               privateKey: String?,
                               preferredReturnDistribution: [Int]? = nil, session: URLSession = .shared) async throws -> ReceiveResult {
        let context = try prepareReceive(token: token, of: mint, seed: seed, privateKey: privateKey,
                                         preferredReturnDistribution: preferredReturnDistribution)
        return try await receive(context: context, session: session)
    }

    /// Outputs for a receive, built before any network call. Reserve `counterIncrease`
    /// before calling `receive(context:session:)` so concurrent operations never reuse a
    /// deterministic derivation index (the mint rejects reused outputs with 11008).
    public struct ReceiveContext: Sendable {
        public let mintURL: URL
        public let unit: String
        let inputs: [Proof]
        let keyset: Keyset
        let outputs: [Output]
        let blindingFactors: [String]
        let secrets: [String]
        let inputDLEQ: Crypto.DLEQVerificationResult
        public let counterIncrease: (keysetID: String, increase: Int)
    }

    /// Validates and unlocks the token and builds its outputs without contacting the mint.
    /// Parameters are the same as `receive(token:of:seed:privateKey:preferredReturnDistribution:session:)`.
    public static func prepareReceive(token: Token,
                                      of mint: Mint,
                                      seed: String?,
                                      privateKey: String?,
                                      preferredReturnDistribution: [Int]? = nil) throws -> ReceiveContext {
        
        // this should check whether proofs are from this mint and not multi unit FIXME: potentially wonky and not very descriptive
        guard token.proofsByMint.count == 1 else {
            logger.error("You tried to receive a token that either contains no proofs at all, or proofs from more than one mint.")
            throw CashuError.invalidToken
        }
        
        if token.proofsByMint.keys.first! != mint.url.absoluteString {
            logger.warning("Mint URL field from token does not seem to match this mints URL.")
        }
        
        guard let tokenProofs = token.proofsByMint.first?.value else {
            throw CashuError.invalidToken
        }
        
        let proofUnit = try singleUnit(for: tokenProofs, of: mint)
        
        guard proofUnit == token.unit else {
            throw CashuError.unitError("Token unit '\(token.unit)' does not match proof unit '\(proofUnit)'.")
        }
        
        // make sure tokens with shortened keyset ids resolve correctly
        var inputProofs = try tokenProofs.withFullKeysetID(of: mint)
        
        var publicKey: String? = nil
        if let privateKey {
            guard let k = try? secp256k1.Schnorr.PrivateKey(dataRepresentation: privateKey.bytes) else {
                throw CashuError.spendingConditionError("Token contains locked proofs but private key was not provided or invalid.")
            }
            publicKey = String(bytes: k.publicKey.dataRepresentation)
        }
        
        switch try token.checkAllInputsLocked(to: publicKey) {
        case .match:
            // TODO: for now we skip failing DLEQ verification alltogether
            
            let proofsWitness = try inputProofs.map { p in
                // FIXME: redundant
                guard let privateKey,
                      let k = try? secp256k1.Schnorr.PrivateKey(dataRepresentation: privateKey.bytes) else {
                    throw CashuError.spendingConditionError("Token contains locked proofs but private key was not provided or invalid.")
                }
                let sigBytes = try k.signature(for: p.secret.data(using: .utf8)!).bytes
                let witness = Proof.Witness(signatures: [String(bytes: sigBytes)])
                return try Proof(keysetID: p.keysetID,
                                 amount: p.amount,
                                 secret: p.secret,
                                 C: p.C,
                                 witness: witness.stringJSON())
            }
            inputProofs = proofsWitness
            
        case .mismatch:
            throw CashuError.spendingConditionError("P2PK locking keys did not match")
        case .noKey:
            throw CashuError.spendingConditionError("The token is locked but no key was provided")
        case .partial:
            throw CashuError.spendingConditionError("Token contains proofs with different spending conditions, which the library can not yet handle.")
        case .notLocked:
            break
        }
        
        let inputDLEQ = try Crypto.checkDLEQ(for: inputProofs, with: mint)
        let returnAmount = try sum(inputProofs) - calculateFee(for: inputProofs, of: mint)
        guard returnAmount > 0 else {
            throw CashuError.insufficientInputs("Token amount does not cover the mint's input fee.")
        }
        let distribution = (preferredReturnDistribution ?? splitIntoBase2Numbers(returnAmount)).sorted()
        guard (try? Onchain.total(distribution)) == returnAmount else {
            throw CashuError.preferredDistributionMismatch(
                "preferredReturnDistribution does not sum to the received amount (\(returnAmount)).")
        }
        guard let keyset = activeKeysetForUnit(proofUnit, mint: mint) else {
            throw CashuError.noActiveKeysetForUnit(proofUnit)
        }
        let (outputs, blindingFactors, secrets) = try Crypto.generateOutputs(
            amounts: distribution,
            keysetID: keyset.keysetID,
            deterministicFactors: seed.map { ($0, keyset.derivationCounter) })
        return ReceiveContext(mintURL: mint.url, unit: proofUnit, inputs: inputProofs, keyset: keyset,
                              outputs: outputs, blindingFactors: blindingFactors, secrets: secrets,
                              inputDLEQ: inputDLEQ,
                              counterIncrease: (keyset.keysetID, seed == nil ? 0 : outputs.count))
    }

    /// Swaps a prepared receive with its mint. Never changes a caller's counters.
    public static func receive(context: ReceiveContext, session: URLSession = .shared) async throws -> ReceiveResult {
        let response = try await Network.post(url: context.mintURL.appending(path: "/v1/swap"),
                                              body: SwapRequest(inputs: stripDLEQ(context.inputs),
                                                                outputs: context.outputs),
                                              expected: SwapResponse.self, session: session)
        guard response.signatures.count == context.outputs.count,
              zip(response.signatures, context.outputs).allSatisfy({ $0.amount == $1.amount }) else {
            throw CashuError.cryptoError("Mint returned \(response.signatures.count) signatures that do not match the \(context.outputs.count) outputs.")
        }
        let proofs = try Crypto.unblindPromises(response.signatures, blindingFactors: context.blindingFactors,
                                                secrets: context.secrets, keyset: context.keyset)
        let outputDLEQ = try Crypto.checkDLEQ(for: proofs, with: Mint(url: context.mintURL, keysets: [context.keyset]))
        return ReceiveResult(proofs: proofs, inputDLEQ: context.inputDLEQ, outputDLEQ: outputDLEQ)
    }
}
