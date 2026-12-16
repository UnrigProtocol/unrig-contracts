// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {ExitMath} from "../../src/lib/ExitMath.sol";
import {ExitIn, ExitOut} from "../../src/interfaces/UnrigTypes.sol";

/// Penalty difference between a split exit and a single exit, measured across leg counts.
///
/// -- Why this test --
///
/// Each leg's penalty is ≥ the exact value, by a margin of at least `0.948·B/WAD`: splitting into `N` legs
/// overcharges by at least `N × 0.948·B/WAD`, so already at `N = 3` it exceeds `2.1034·B/WAD + 1 wei`.
/// That figure was derived for two legs and is not a total bound for an arbitrary split.
///
/// -- Mechanism (why the difference is linear in the leg count) --
///
/// In `exitStep`, `b = M − W`. In a split exit every leg reduces `W` and `M` by the same amount
/// ⟹ `b` stays equal to `B` (the "`B` does not change" point in WP Ch.1, "1.2 Early Exit and Penalty
/// Pricing"). Each leg independently runs
///
/// ```
///   ln  = lnWad(mulDivUp(M_i, WAD, M_i − h_i)) + EPS_LN
///   pen = mulDivUp(B, ln, WAD)                      // rounds up
/// ```
///
/// ⟹ each leg pays its own `EPS_LN` and its own round-up: about `EPS_LN·B/WAD + 1 wei` per leg, so the
/// total difference ≈ `(N − 1) × (EPS_LN·B/WAD + 1 wei)`. Over the reals the true `ln` terms telescope
/// exactly (`Σ ln(M_i/(M_i−h_i)) = ln(M/(M−h))`), so the difference comes entirely from these two terms,
/// not from the logarithm itself.
///
/// -- What this pins --
///
/// It does not assert any exact wei amount (that would go red whenever `EPS_LN` or the library changes,
/// which is not a defect). It pins how the difference behaves:
///   (a) the difference never decreases as `N` grows;
///   (b) the difference exceeds the two-leg bound `2.1034·B/WAD + 1 wei`;
///   (c) the total difference is at most `N × (3.06·B/WAD + 1 wei)` (the per-leg bound from `_perLegCap`).
///
/// Parameters: `W = 100e18`, `M = 1000e18` (⟹ `B = 900e18`), `h = 60e18`.
contract ExitSplitBoundTest is TestBase {
    uint256 constant WAD = 1e18;

    uint256 constant W0 = 100e18;
    uint256 constant M0 = 1000e18;
    uint256 constant B0 = M0 - W0; // 900e18
    uint256 constant H = 60e18;

    /// `pp` and `res` only affect `keep`/`penR`/`released`, not the penalty; `PP` is large so it cannot interfere.
    uint256 constant PP = 1_000_000e18;
    uint256 constant RES = 0;

    /// The "total bound" derived for two legs. This test shows it is exceeded.
    function _oldBound() internal pure returns (uint256) {
        return (21034 * B0) / (10000 * WAD) + 1;
    }

    /// Upper bound on the per-leg overcharge, with upward and downward terms derived separately.
    /// One leg's penalty is `mulDivUp(B, lnWad(ratio) + EPS_LN, WAD)`, against the exact value `B·ln(M/(M−h))`:
    ///
    /// Upward terms (raise the penalty)
    ///   (1) `EPS_LN = 2` (WAD units), always added;
    ///   (2) `ratio = mulDivUp(M, WAD, M−h)` rounds up ⟹ `ln` is high by ≤ WAD/ratio ≤ 1;
    ///   (3) `lnWad` over-reports by at most ≈ 0.0517 (witness `ratio = 79228162514264337610808648371`,
    ///       over-report 0.051651399);
    ///   (4) the outer `mulDivUp` rounds up, ≤ 1 wei.
    /// ⟹ per leg ≤ `(2 + 1 + 0.0517)·B/WAD + 1 wei = 3.0517·B/WAD + 1 wei`; 3.06 is used as a conservative factor.
    ///
    /// Downward term (lowers the penalty): `lnWad` under-reports by at most 1.0516514.
    /// This sets the lower bound: each leg overcharges by at least `2 − 1.0517 = 0.948·B/WAD`.
    function _perLegCap() internal pure returns (uint256) {
        return (306 * B0) / (100 * WAD) + 1;
    }

    /// The `2.1034` factor, kept separately for (b).
    function _oldPerLeg() internal pure returns (uint256) {
        return (21034 * B0) / (10000 * WAD) + 1;
    }

    /// Exits `H` in `n` equal legs one after another and returns the total penalty.
    /// The last leg takes the remainder of the division, so the legs add up to exactly `H`.
    function _splitPenalty(uint256 n) internal pure returns (uint256 total) {
        uint256 w = W0;
        uint256 m = M0;
        uint256 each = H / n;
        for (uint256 i = 0; i < n; ++i) {
            uint256 h = i + 1 == n ? H - each * (n - 1) : each;
            ExitOut memory r = ExitMath.exitStep(ExitIn({W: w, M: m, h: h, pp: PP, res: RES}));
            total += r.penalty;
            // after the exit, the option and the whole market both drop by h ⟹ b is unchanged
            w -= h;
            m -= h;
        }
    }

    // =============== Precondition test (would pass either way) ===============

    /// Precondition: `b` equals `B` throughout the split exit.
    /// The argument that the difference comes only from `EPS_LN` and rounding rests entirely on this; if it
    /// fails, the explanation behind the three tests below fails too.
    function test_premise_b_is_invariant_across_legs() public pure {
        uint256 w = W0;
        uint256 m = M0;
        uint256 each = H / 10;
        for (uint256 i = 0; i < 10; ++i) {
            assertEq(m - w, B0, "P1: b equals B before every leg");
            w -= each;
            m -= each;
        }
        assertEq(m - w, B0, "P1: b still equals B after the last leg");
    }

    // =============== Readout (logs only, no assertions on exact values) ===============

    function test_report_split_penalties_by_leg_count() public pure {
        uint256 one = _splitPenalty(1);
        log("single-exit penalty", one);
        log("B/WAD (wei per 1.0 of coefficient)", B0 / WAD);
        log(unicode"two-leg total bound 2.1034·B/WAD + 1", _oldBound());
        log(unicode"per-leg overcharge cap 3.06·B/WAD + 1", _perLegCap());
        uint256[6] memory ns = [uint256(1), 2, 3, 5, 10, 20];
        for (uint256 i = 0; i < ns.length; ++i) {
            uint256 t = _splitPenalty(ns[i]);
            log("-- leg count n", ns[i]);
            log("   total penalty", t);
            log("   excess over single exit (wei)", t - one);
        }
    }

    // =============== Three tests that catch a defect (behavior, not exact values) ===============

    /// (a) The difference never decreases as the leg count grows.
    function test_difference_is_monotone_in_leg_count() public pure {
        uint256 prev = _splitPenalty(1);
        uint256[5] memory ns = [uint256(2), 3, 5, 10, 20];
        for (uint256 i = 0; i < ns.length; ++i) {
            uint256 cur = _splitPenalty(ns[i]);
            assertGe(cur, prev, "A: a finer split never lowers the total penalty");
            prev = cur;
        }
    }

    /// (b) The "total bound" derived for two legs is exceeded at n = 10.
    function test_old_total_bound_is_exceeded_at_ten_legs() public pure {
        uint256 diff = _splitPenalty(10) - _splitPenalty(1);
        assertGe(diff, _oldBound(), "B: the ten-leg difference already exceeds the two-leg total bound");
    }

    /// (c) The total difference is at most `n × _perLegCap()`, i.e. `n × (3.06·B/WAD + 1 wei)`.
    ///
    /// Changing `n` re-splits every leg rather than adding one leg to the existing split: every `h_i` changes,
    /// so the rounding in `mulDivUp` and `lnWad` lands differently on every leg. The bound is therefore on
    /// the total (`n` legs, each with its own `EPS_LN` and round-up), not on each step from n − 1 to n.
    /// The per-leg overcharge bound is derived at `_perLegCap()`.
    function test_total_difference_within_mechanism_cap() public pure {
        uint256 one = _splitPenalty(1);
        uint256 cap1 = _perLegCap();
        for (uint256 n = 2; n <= 20; ++n) {
            uint256 diff = _splitPenalty(n) - one;
            assertLe(diff, n * cap1, "C: total difference is at most n * per-leg cap");
        }
    }
}
