/// Per-direction anti-replay sliding window over packet counters / sequence IDs,
/// modelled on the RFC 6479 / IPsec ESP scheme.
///
/// The receiver tracks the highest counter seen plus a bitmap of the most
/// recent `size` counters. A packet is rejected if its counter is at or below
/// the bottom of the window (too old) or if its bit is already set (replayed).
/// Accepting a packet advances the window and sets its bit.
///
/// - `.monotonicAEAD`: strictly non-wrapping 64-bit monotonic counter space for
///   AEAD transport channels (`DroneSecureChannel`, `SecureChannelCore`, etc.).
///   Forbids modular wraparound (`UInt64.max -> 0`) and guards fresh windows
///   (`high < size`) against underflow jumps into `[UInt64.max - size + 1 ... UInt64.max]`.
/// - `.wrappingSerial`: RFC 1982 modular serial arithmetic strictly for
///   non-AEAD delivery tracking (`AckTracker`).
struct ReplayWindow: Sendable {

    enum Mode: Equatable, Sendable {
        case monotonicAEAD
        case wrappingSerial
    }

    /// Window size in counters. The protocol spec mandates 1024.
    static let defaultSize: UInt64 = 1024
    /// Safe upper bound for the dense bitmap (1 Mi counters = 128 KiB).
    static let maxSize: UInt64 = 1 << 20
    private static let halfSpace: UInt64 = UInt64.max / 2 + 1

    private let size: UInt64
    private let mode: Mode
    private let ringMask: UInt64
    private let isExactRingSize: Bool
    /// Highest counter accepted so far; `nil` until the first accept.
    private var highest: UInt64?
    private var bits: [UInt64]
    private(set) var retainedCount = 0

    init(size: UInt64 = ReplayWindow.defaultSize, mode: Mode = .monotonicAEAD) {
        precondition(size > 0 && size <= ReplayWindow.maxSize)
        self.size = size
        self.mode = mode
        var ringCapacity = 64
        while UInt64(ringCapacity) < size {
            ringCapacity &<<= 1
        }
        ringMask = UInt64(ringCapacity - 1)
        isExactRingSize = UInt64(ringCapacity) == size
        bits = [UInt64](repeating: 0, count: ringCapacity &>> 6)
    }

    /// Returns `true` if `accept(_:)` would accept `counter`, without mutating
    /// window state. Callers can reject replayed or too-old packets before
    /// AEAD decryption, then call `accept(_:)` only after authentication passes.
    func canAccept(_ counter: UInt64) -> Bool {
        guard let high = highest else { return true }
        if counter == high { return false }

        switch mode {
        case .monotonicAEAD:
            if counter > high {
                // Reject wraparound/underflow jumps (including `[UInt64.max - size + 1 ... UInt64.max]`
                // on fresh windows where `high < size`).
                return (counter - high) < Self.halfSpace
            }
            let age = high - counter
            if age >= size { return false }
            return !containsBit(at: Int(counter & ringMask))

        case .wrappingSerial:
            let forwardDistance = counter &- high
            if forwardDistance < Self.halfSpace { return true }

            let age = high &- counter
            if age >= size { return false }
            return !containsBit(at: Int(counter & ringMask))
        }
    }

    /// Returns `true` and records the counter if it is fresh; returns `false`
    /// (and changes nothing) if it is a replay or below the window.
    mutating func accept(_ counter: UInt64) -> Bool {
        guard let high = highest else {
            highest = counter
            setBit(at: Int(counter & ringMask))
            return true
        }

        if counter == high { return false }

        switch mode {
        case .monotonicAEAD:
            if counter > high {
                let forwardDistance = counter - high
                guard forwardDistance < Self.halfSpace else { return false }
                let slot = Int(counter & ringMask)
                if forwardDistance == 1 {
                    if !isExactRingSize, counter >= size {
                        clearBit(at: Int((counter - size) & ringMask))
                    }
                    let word = slot &>> 6
                    let mask = UInt64(1) &<< (slot & 63)
                    if bits[word] & mask == 0 {
                        bits[word] |= mask
                        retainedCount += 1
                    }
                    highest = counter
                    return true
                }

                if forwardDistance >= size {
                    for index in bits.indices {
                        bits[index] = 0
                    }
                    retainedCount = 0
                } else if counter >= size {
                    let oldBottom: UInt64 = high >= size ? (high - size + 1) : 0
                    let newBottom = counter - size + 1
                    if newBottom > oldBottom {
                        clearRange(startingAt: Int(oldBottom & ringMask), count: Int(newBottom - oldBottom))
                    }
                }
                highest = counter
                setBit(at: slot)
                return true
            }

            let age = high - counter
            if age >= size { return false }
            return acceptWithinWindow(counter)

        case .wrappingSerial:
            // RFC 1982-style serial arithmetic: a small wrapping subtraction means
            // `counter` is ahead, including UInt64.max -> 0 rollover. A difference
            // of half the sequence space or more is treated as old.
            let forwardDistance = counter &- high
            if forwardDistance < Self.halfSpace {
                let slot = Int(counter & ringMask)
                if forwardDistance == 1 {
                    if !isExactRingSize {
                        clearBit(at: Int((counter &- size) & ringMask))
                    }
                    let word = slot &>> 6
                    let mask = UInt64(1) &<< (slot & 63)
                    if bits[word] & mask == 0 {
                        bits[word] |= mask
                        retainedCount += 1
                    }
                    highest = counter
                    return true
                }

                if forwardDistance >= size {
                    for index in bits.indices {
                        bits[index] = 0
                    }
                    retainedCount = 0
                } else {
                    let evictStart = Int((high &- size &+ 1) & ringMask)
                    clearRange(startingAt: evictStart, count: Int(forwardDistance))
                }
                highest = counter
                setBit(at: slot)
                return true
            }

            let age = high &- counter
            if age >= size { return false }
            return acceptWithinWindow(counter)
        }
    }

    func contains(_ counter: UInt64) -> Bool {
        guard let high = highest else { return false }
        if counter == high { return true }
        switch mode {
        case .monotonicAEAD:
            guard counter < high else { return false }
            let age = high - counter
            return age < size && containsBit(at: Int(counter & ringMask))
        case .wrappingSerial:
            if counter &- high < Self.halfSpace { return false }
            let age = high &- counter
            return age < size && containsBit(at: Int(counter & ringMask))
        }
    }

    /// Clears all recorded counters in place without reallocating the bitmap.
    mutating func reset() {
        highest = nil
        retainedCount = 0
        for index in bits.indices {
            bits[index] = 0
        }
    }

    private mutating func acceptWithinWindow(_ counter: UInt64) -> Bool {
        let slot = Int(counter & ringMask)
        let word = slot &>> 6
        let mask = UInt64(1) &<< (slot & 63)
        if bits[word] & mask != 0 { return false }
        bits[word] |= mask
        retainedCount += 1
        return true
    }

    private func containsBit(at slot: Int) -> Bool {
        bits[slot &>> 6] & (UInt64(1) &<< (slot & 63)) != 0
    }

    private mutating func setBit(at slot: Int) {
        bits[slot &>> 6] |= UInt64(1) &<< (slot & 63)
        retainedCount += 1
    }

    private mutating func clearBit(at slot: Int) {
        let word = slot &>> 6
        let mask = UInt64(1) &<< (slot & 63)
        guard bits[word] & mask != 0 else { return }
        bits[word] &= ~mask
        retainedCount -= 1
    }

    private mutating func clearRange(startingAt startSlot: Int, count: Int) {
        var remaining = count
        var slot = startSlot
        let wordMask = bits.count - 1
        while remaining > 0 {
            let wordIndex = (slot &>> 6) & wordMask
            let bitOffset = slot & 63
            let bitsInWord = min(remaining, 64 - bitOffset)
            let mask: UInt64 = bitsInWord == 64
                ? ~UInt64(0)
                : ((UInt64(1) &<< bitsInWord) &- 1) &<< bitOffset
            let cleared = bits[wordIndex] & mask
            if cleared != 0 {
                bits[wordIndex] &= ~mask
                retainedCount -= cleared.nonzeroBitCount
            }
            slot &+= bitsInWord
            remaining -= bitsInWord
        }
    }
}
