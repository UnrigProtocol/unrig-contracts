// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {W_SCALE} from "../interfaces/UnrigTypes.sol";

/// @title MarketAcc
/// @notice Current values of the two accumulators G and T: the single source used by Markets, MarketsSplit
/// and LensMarkets. LensMarkets computes the current G and T from raw slots with these same functions,
/// so all three give bit-identical values.
library MarketAcc {
    /// Clamps time to the market end: lazy updates always use min(block.timestamp, endTime).
    function clamp(uint40 endTime) internal view returns (uint40) {
        return block.timestamp < endTime ? uint40(block.timestamp) : endTime;
    }

    /// Current value of the market accumulator G at t. G is frozen while p == 0 (market empty), the same
    /// convention as T_acc freezing while an option has no positions.
    function gAt(uint256 g, uint40 tG, uint256 p, uint40 t) internal pure returns (uint256) {
        if (p != 0 && t > tG) return g + ((uint256(t) - uint256(tG)) * W_SCALE) / p;
        return g;
    }

    /// Current value of the option accumulator T at t; the increment inc - (G - GI) is clamped at zero.
    /// When t == tI and G > GI, inc = 0 <= G - GI, so T is unchanged, matching the stored lazy update.
    function tAt(uint256 tv, uint40 tI, uint256 gi, uint256 w, uint256 g, uint40 t) internal pure returns (uint256) {
        if (w != 0 && t > tI) {
            uint256 inc = ((uint256(t) - uint256(tI)) * W_SCALE) / w;
            uint256 dg = g - gi;
            if (inc > dg) return tv + (inc - dg);
        }
        return tv;
    }
}
