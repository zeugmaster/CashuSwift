import SwiftCBOR

extension CBOR {
    /// Nesting limit for untrusted CBOR. Tokens and payment requests nest about six levels deep.
    static let untrustedMaximumDepth = 32

    /// Decodes attacker-controlled bytes (`cashuB` tokens, `creqA` payment requests).
    ///
    /// SwiftCBOR allocates declared lengths up front, recurses without a depth limit by
    /// default and traps on maps keyed by maps or arrays (their hash depends on iteration
    /// order), so the bytes are walked and bounds-checked before SwiftCBOR sees them.
    static func decodeUntrusted(_ bytes: [UInt8]) throws -> CBOR? {
        var position = 0
        try skipItem(bytes, at: &position, depth: 0)
        return try CBOR.decode(bytes, options: CBOROptions(maximumDepth: untrustedMaximumDepth))
    }

    /// Skips one data item and returns its major type. Throws unless every declared length
    /// fits in the remaining bytes, nesting stays within the limit, map keys are integers or
    /// strings and no reserved or misplaced break encodings occur.
    @discardableResult
    private static func skipItem(_ bytes: [UInt8], at i: inout Int, depth: Int) throws -> UInt8 {
        guard depth <= untrustedMaximumDepth else { throw CBORError.maximumDepthExceeded }
        guard i < bytes.count else { throw CBORError.unfinishedSequence }
        let major = bytes[i] >> 5, info = bytes[i] & 0x1f
        i += 1

        var argument = UInt64(info)
        switch info {
        case 24...27:
            let size = 1 << Int(info - 24)
            guard bytes.count - i >= size else { throw CBORError.unfinishedSequence }
            argument = bytes[i ..< i + size].reduce(0) { $0 << 8 | UInt64($1) }
            i += size
        case 28...30:
            throw CBORError.wrongTypeInsideSequence // reserved
        default:
            break
        }
        let indefinite = info == 31
        let remaining = UInt64(bytes.count - i)

        switch (major, indefinite) {
        case (2, true), (3, true):
            // Chunks must be definite strings of the same type.
            while try !consumeBreak(bytes, at: &i) {
                guard bytes[i] >> 5 == major, bytes[i] & 0x1f != 31 else { throw CBORError.wrongTypeInsideSequence }
                try skipItem(bytes, at: &i, depth: depth + 1)
            }
        case (2, false), (3, false):
            guard argument <= remaining else { throw CBORError.unfinishedSequence }
            i += Int(argument)
        case (4, true), (5, true):
            while try !consumeBreak(bytes, at: &i) {
                try skipEntry(bytes, at: &i, depth: depth + 1, isMapEntry: major == 5)
            }
        case (4, false), (5, false):
            // Every item takes at least one byte, so the count is bounded by the input.
            guard argument <= remaining / (major == 5 ? 2 : 1) else { throw CBORError.unfinishedSequence }
            for _ in 0 ..< argument {
                try skipEntry(bytes, at: &i, depth: depth + 1, isMapEntry: major == 5)
            }
        case (6, false):
            try skipItem(bytes, at: &i, depth: depth + 1)
        case (_, false):
            break // integers, simple values and floats carry no content
        default:
            throw CBORError.wrongTypeInsideSequence // indefinite integer or tag, or a stray break
        }
        return major
    }

    private static func skipEntry(_ bytes: [UInt8], at i: inout Int, depth: Int, isMapEntry: Bool) throws {
        let major = try skipItem(bytes, at: &i, depth: depth)
        if isMapEntry {
            guard major <= 3 else { throw CBORError.wrongTypeInsideSequence }
            try skipItem(bytes, at: &i, depth: depth)
        }
    }

    private static func consumeBreak(_ bytes: [UInt8], at i: inout Int) throws -> Bool {
        guard i < bytes.count else { throw CBORError.unfinishedSequence }
        guard bytes[i] == 0xff else { return false }
        i += 1
        return true
    }
}
