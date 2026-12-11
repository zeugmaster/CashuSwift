//
//  File.swift
//  CashuSwift
//
//  Created by zm on 07.04.25.
//

import Foundation
import secp256k1
import OSLog

fileprivate let logger = Logger.init(subsystem: "CashuSwift", category: "wallet")

extension CashuSwift {
    /// Loads a mint from the given URL.
    /// - Parameters:
    ///   - url: The URL of the mint to load
    ///   - type: The type conforming to `MintRepresenting` to return (defaults to `Mint`)
    /// - Returns: An instance of the specified mint type with loaded keysets
    /// - Throws: An error if the mint cannot be loaded
    public static func loadMint<T: MintRepresenting>(url:URL, type:T.Type = Mint.self, session: URLSession = .shared) async throws -> T {
        let keysetList = try await Network.get(url: url.appending(path: "/v1/keysets"),
                                               expected: KeysetList.self, session: session)
        var keysetsWithKeys = [Keyset]()
        for keyset in keysetList.keysets {
            keysetsWithKeys.append(try await withKeys(keyset, mintURL: url, session: session))
        }
        
        return T(url: url, keysets: keysetsWithKeys)
    }
    
    public static func loadMintInfo(from mint:Mint, session: URLSession = .shared) async throws -> Mint.Info {
        return try await Network.get(url: mint.url.appending(path: "v1/info"),
                                     expected: Mint.Info.self, session: session)
    }
    
    /// Updates a mint's keysets from the remote mint.
    /// - Parameter mint: The mint instance to update (passed as inout)
    /// - Throws: An error if the update fails
    public static func update(_ mint: inout MintRepresenting, session: URLSession = .shared) async throws {
        let mintURL = mint.url  // Create a local copy of the URL
        let remoteKeysetList = try await Network.get(url: mintURL.appending(path: "/v1/keysets"),
                                                     expected: KeysetList.self, session: session)
        
        let remoteIDs = remoteKeysetList.keysets.reduce(into: [String:Bool]()) { partialResult, keyset in
            partialResult[keyset.keysetID] = keyset.active
        }
        
        let localIDs = mint.keysets.reduce(into: [String:Bool]()) { partialResult, keyset in
            partialResult[keyset.keysetID] = keyset.active
        }
        
        logger.debug("Updating local representation of mint \(mintURL)...")
        
        if remoteIDs != localIDs {
            logger.debug("List of keysets changed.")
            var keysetsWithKeys = [Keyset]()
            for keyset in remoteKeysetList.keysets {
                keysetsWithKeys.append(try await withKeys(keyset, mintURL: mintURL, session: session))
            }
            mint.keysets = keysetsWithKeys
        } else {
            logger.debug("No changes in list of keysets.")
        }
    }
    
    public static func updatedKeysetsForMint(_ mint:MintRepresenting, session: URLSession = .shared) async throws -> [Keyset] {
        let mintURL = mint.url
        let remoteKeysetList = try await Network.get(url: mintURL.appending(path: "/v1/keysets"),
                                                     expected: KeysetList.self, session: session)
        
        let remoteIDs = remoteKeysetList.keysets.reduce(into: [String:Bool]()) { partialResult, keyset in
            partialResult[keyset.keysetID] = keyset.active
        }
        
        let localIDs = mint.keysets.reduce(into: [String:Bool]()) { partialResult, keyset in
            partialResult[keyset.keysetID] = keyset.active
        }
        
        logger.debug("Updating local representation of mint \(mintURL)...")
        
        if remoteIDs != localIDs {
            logger.debug("List of keysets changed.")
            var keysetsWithKeys = [Keyset]()
            for keyset in remoteKeysetList.keysets {
                var new = try await withKeys(keyset, mintURL: mintURL, session: session)
                
                let detsecCounter = mint.keysets.first(where: {$0.keysetID == keyset.keysetID})?.derivationCounter ?? 0
                new.derivationCounter = detsecCounter
                keysetsWithKeys.append(new)
            }
            return keysetsWithKeys
        } else {
            logger.debug("No changes in list of keysets.")
            return mint.keysets
        }
    }
    
    /// Fetches a keyset's keys and checks the keyset before it enters the wallet: the mint must
    /// return keys, amounts must be positive integers, the fee rate must not be negative and the
    /// ID must match the keys. The derivation counter is wallet state and never taken from the mint.
    private static func withKeys(_ keyset: Keyset, mintURL: URL, session: URLSession) async throws -> Keyset {
        guard let remote = try await Network.get(url: mintURL.appending(path: "/v1/keys/\(keyset.keysetID.urlSafe)"),
                                                 expected: KeysetList.self, session: session).keysets.first else {
            throw CashuError.invalidKeysetID("Mint returned no keys for keyset \(keyset.keysetID).")
        }
        var new = keyset
        new.keys = remote.keys
        new.derivationCounter = 0
        guard !new.keys.isEmpty,
              // UInt64, not Int: Nutshell keysets advertise a 2^63 key.
              new.keys.keys.allSatisfy({ amount in UInt64(amount).map { $0 > 0 && String($0) == amount } ?? false }),
              new.inputFeePPK >= 0,
              new.validID else {
            throw CashuError.invalidKeysetID("Keyset \(keyset.keysetID) does not match its keys or has invalid amounts or fees.")
        }
        return new
    }
    
    public static func loadMint(url: URL, session: URLSession = .shared) async throws -> Mint {
        return try await loadMint(url: url, type: Mint.self, session: session)
    }
}
