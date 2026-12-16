// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {ExitIn, ExitOut} from "../interfaces/UnrigTypes.sol";
import {FixedPointMathLib} from "./FixedPointMathLib.sol";

// FixedPointMathLib is an unmodified copy of Solady FixedPointMathLib v0.1.26
// (commit acd959aa4bd04720d640bf4e6a5c71037510cc4b).

/// @title ExitMath
/// @notice Exit pricing, step 3 of an exit (WP Ch.1, "1.2 Early Exit and Penalty Pricing").
/// @dev The single source of the formula: Markets calls it directly, MarketMath wraps it for MarketsSplit, and
/// LensMarkets.quoteExit calls it as an internal library, so the same code serves both contract layouts.
///
/// EPS_LN is defined only here; to change it, change this one place.
library ExitMath {
    uint256 private constant WAD = 1e18;
    /// EPS_LN, in units of 1e-18, is added to the lnWad result so that the penalty rounds up: lnWad is an
    /// approximation that can return less than the exact ln, and an under-reported ln would make the
    /// penalty too low. EPS_LN must be at least lnWad's largest under-report on this function's domain;
    /// if lnWad in FixedPointMathLib changes, EPS_LN must be re-derived in the same edit.
    ///
    /// The penalty must not be below the exact value B*ln(M/(M-h)) (WP Ch.1, "1.2 Early Exit and Penalty Pricing"): the
    /// ratio and the penalty are rounded up with mulDivUp and EPS_LN is added to ln. The result is then capped at h.
    /// Each call rounds up on its own, so an exit split into several steps can have a different total penalty from one
    /// step with the same total h (WP Ch.1, "1.2 Early Exit and Penalty Pricing").
    uint256 private constant EPS_LN = 2;

    function exitStep(ExitIn memory x) internal pure returns (ExitOut memory r) {
        uint256 b = x.M - x.W; // B = principal on the other side (WP Ch.1, "1.2 Early Exit and Penalty Pricing")
        if (b == 0) {
            // Penalty is 0 (WP Ch.1, "1.2 Early Exit and Penalty Pricing"); also avoids dividing by M - h == 0.
            r.net = x.h;
        } else {
            uint256 ratio = FixedPointMathLib.mulDivUp(x.M, WAD, x.M - x.h);
            uint256 ln = uint256(FixedPointMathLib.lnWad(int256(ratio))) + EPS_LN;
            uint256 pen = FixedPointMathLib.mulDivUp(b, ln, WAD); // rounds up
            if (pen > x.h) pen = x.h; // cap at h with min instead of reverting
            r.penalty = pen;
            r.net = x.h - pen;
        }
        uint256 pp = x.pp;
        uint256 keep = FixedPointMathLib.mulDiv(x.res, pp - x.h, pp);
        uint256 penR = FixedPointMathLib.mulDiv(x.res, r.penalty, pp);
        r.keep = keep;
        r.penR = penR;
        r.released = x.res - keep - penR;
    }
}
