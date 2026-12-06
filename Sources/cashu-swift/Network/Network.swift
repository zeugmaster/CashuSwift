//
//  File.swift
//  
//
//  Created by zm on 25.05.24.
//

import Foundation
import OSLog

fileprivate let logger = Logger(subsystem: "cashu-swift", category: "Network")

struct Network {
    
    private init() {}

    // The onchain path preserves HTTP and transport failures for reconciliation.
    // Existing backends retain their public error behavior.
    static func strictGet<T: Decodable>(url: URL, expected: T.Type, timeout: Double? = nil, session: URLSession) async throws -> T {
        try await strictResponse(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                           timeoutInterval: timeout ?? session.configuration.timeoutIntervalForRequest), expected: expected, session: session)
    }

    static func strictPost<I: Encodable, T: Decodable>(url: URL, body: I, expected: T.Type,
                                                      timeout: Double? = nil, session: URLSession) async throws -> T {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout ?? session.configuration.timeoutIntervalForRequest)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return try await strictResponse(request, expected: expected, session: session)
    }

    private struct MintError: Decodable { let code: Int }

    private static func strictResponse<T: Decodable>(_ request: URLRequest, expected: T.Type, session: URLSession) async throws -> T {
        try Task.checkCancellation()
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw CashuSwift.Onchain.Error.invalidResponse }
        let mintError = try? JSONDecoder().decode(MintError.self, from: data)
        guard (200..<300).contains(http.statusCode), mintError == nil else {
            throw CashuSwift.Onchain.Error.http(status: http.statusCode, mintCode: mintError?.code)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
    
    enum Error: Swift.Error {
        case decoding(data: Data)
        case encoding
    }
    
    ///Make a HTTP GET request to the specified URL, returns the decoded response of the expected type T or an error if decoding fails
    ///Uses the session timeout unless an explicit request timeout is supplied.
    static func get<T:Decodable>(url:URL, expected:T.Type, timeout: Double? = nil, session: URLSession) async throws -> T {
        var req = URLRequest(url: url, timeoutInterval: timeout ?? session.configuration.timeoutIntervalForRequest)
        req.httpMethod = "GET"
        
        try Task.checkCancellation()
        guard let (data, _) = try? await session.data(for: req) else {
            try Task.checkCancellation()
            throw CashuError.networkError
        }
        try Task.checkCancellation()
        
        do {
            let decoded = try JSONDecoder().decode(T.self, from: data)
            return decoded
        } catch {
            throw parse(data)
        }
    }
    
    ///Make a HTTP GET request to the specified URL, returns Data if available. 
    ///Uses the session timeout unless an explicit request timeout is supplied.
    static func get(url:URL, timeout: Double? = nil, session: URLSession) async throws -> Data?{
        var req = URLRequest(url: url, timeoutInterval: timeout ?? session.configuration.timeoutIntervalForRequest)
        req.httpMethod = "GET"
        
        try Task.checkCancellation()
        guard let (data, _) = try? await session.data(for: req) else {
            try Task.checkCancellation()
            throw CashuError.networkError
        }
        try Task.checkCancellation()

        return data
    }
    
    ///Makes a HTTP POST request to the specified URL, with the body as an object of type `I` that conforms to `Codable`
    ///returns the decoded response of the expected type `T` or an error if decoding fails
    ///Uses the session timeout unless an explicit request timeout is supplied.
    static func post<I:Encodable, T:Decodable>(url:URL, body:I, expected:T.Type, timeout: Double? = nil, session: URLSession) async throws -> T {
        var req = URLRequest(url: url, timeoutInterval: timeout ?? session.configuration.timeoutIntervalForRequest)
        req.httpMethod = "POST"
        req.addValue("application/json", forHTTPHeaderField: "Content-Type")
        
        guard let payload = try? JSONEncoder().encode(body) else {
            throw Error.encoding
        }
        
        req.httpBody = payload
        
        try Task.checkCancellation()
        guard let (data, _) = try? await session.data(for: req) else {
            try Task.checkCancellation()
            throw CashuError.networkError
        }
        try Task.checkCancellation()
        
        do {
            let decoded = try JSONDecoder().decode(T.self, from: data)
            return decoded
        } catch {
            throw parse(data)
        }
    }
    
    static func parse(_ data: Data) -> Swift.Error {
        struct ErrorResponse: Decodable { let code: Int?; let detail: String? }
        guard let response = try? JSONDecoder().decode(ErrorResponse.self, from: data),
              response.code != nil || response.detail != nil else {
            return CashuError.unknownError(String(data: data, encoding: .utf8)
                ?? "Could not decode server response data of length \(data.count) bytes.")
        }
        return mintError(code: response.code, detail: response.detail ?? "")
    }

    /// Maps NUT error codes: https://github.com/cashubtc/nuts/blob/main/error_codes.md
    static func mintError(code: Int?, detail: String) -> Swift.Error {
        switch code {
        case 10002, 11003: return CashuError.blindedMessageAlreadySigned
        case 11001: return CashuError.alreadySpent
        case 11002: return CashuError.proofsPending
        case 11004: return CashuError.outputsPending
        case 11005: return CashuError.transactionUnbalanced
        case 11006: return CashuError.amountOutsideOfLimitRange
        case 11007: return CashuError.duplicateInputs
        case 11008: return CashuError.duplicateOutputs
        case 11009, 11010: return CashuError.unitError(detail)
        case 11013: return CashuError.unitIsNotSupported(detail)
        case 12001: return CashuError.keysetUnknown
        case 12002: return CashuError.keysetInactive
        case 12003: return CashuError.keysetExpired
        case 20001, 2001: return CashuError.quoteNotPaid // 2001: a typo in older nutshell versions
        case 20002: return CashuError.proofsAlreadyIssuedForQuote
        case 20003: return CashuError.mintingDisabled
        case 20005: return CashuError.quoteIsPending
        case 20006: return CashuError.invoiceAlreadyPaid
        case 20007: return CashuError.quoteIsExpired
        default: return CashuError.unknownError(detail.isEmpty ? "Mint error code \(code.map(String.init) ?? "none")" : detail)
        }
    }
}
