import CryptoKit
import Foundation

/// The order blind takes are shown in: SplitMix64, so one seed always gives one order.
/// A saved comparison depends on it. Any change here, or to how a seed is made, would reorder it.
struct BlindShuffle {
    private var state: UInt64

    init(state: UInt64) {
        self.state = state
    }

    init(seedText: String) {
        let seed = SHA256.hash(data: Data(seedText.utf8)).prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    private mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func shuffle(_ items: inout [some Any]) {
        guard items.count > 1 else { return }
        for index in stride(from: items.count - 1, through: 1, by: -1) {
            let swapIndex = Int(next() % UInt64(index + 1))
            if swapIndex != index { items.swapAt(index, swapIndex) }
        }
    }
}
