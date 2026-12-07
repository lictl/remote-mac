import Foundation

/// Adaptive bitrate controller (pure logic, unit-testable). Input: delivery ratio (client
/// received fps / host sent fps); output: new bitrate. **Protective AIMD**: clear frame loss →
/// fast multiplicative decrease (keeps input responsive); sustained health → slow additive
/// increase (up to the ceiling).
///
/// By default ceiling = start bitrate = configured value ⇒ **only ever decreases** (pure
/// protection; no upward probing = no oscillation). For "sharper when the network is good", set
/// the ceiling above the start (env REMOTEMAC_WAN_BITRATE_MAX) to allow upward probing.
struct AdaptiveBitrateController {
    let floorBps: Int
    let ceilingBps: Int
    private(set) var bitrate: Int
    private var goodStreak = 0

    /// Delivery ratio below this = congestion/frame loss → decrease.
    static let congestedRatio = 0.85
    /// Delivery ratio above this = healthy.
    static let healthyRatio = 0.95
    /// Consecutive healthy reports needed to step up (rides out jitter instead of jumping at the first good sample).
    static let raiseStreak = 3
    static let downFactor = 0.75      // congested: drop to 75%
    static let upStepBps = 1_000_000  // healthy: +1Mbps per step

    init(start: Int, floor: Int, ceiling: Int) {
        self.floorBps = floor
        self.ceilingBps = max(floor, ceiling)
        self.bitrate = min(max(start, floor), self.ceilingBps)
    }

    /// Feeds one delivery ratio and returns the (possibly updated) bitrate. `deliveryRatio` = clientFps/hostFps; 1.0 = no loss.
    @discardableResult
    mutating func update(deliveryRatio r: Double) -> Int {
        if r < AdaptiveBitrateController.congestedRatio {
            bitrate = max(floorBps, Int(Double(bitrate) * AdaptiveBitrateController.downFactor))
            goodStreak = 0
        } else if r >= AdaptiveBitrateController.healthyRatio {
            goodStreak += 1
            if goodStreak >= AdaptiveBitrateController.raiseStreak {
                bitrate = min(ceilingBps, bitrate + AdaptiveBitrateController.upStepBps)
                goodStreak = 0
            }
        } else {
            goodStreak = 0   // middle band: hold
        }
        return bitrate
    }
}
