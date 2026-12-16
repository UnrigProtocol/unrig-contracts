// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {FixedPointMathLib} from "../../src/lib/FixedPointMathLib.sol";

/// `lnWad`'s error profile, and the `EPS_LN` it determines.
///
/// ───── Measurement method and sample range ─────
///
/// What is measured: the output of the bytecode that actually ships, i.e. `lnWad` in
/// `src/lib/FixedPointMathLib.sol` (Solady v0.1.26, file unmodified). It is not re-implemented in Python:
/// a re-implementation would be a second implementation that has to match bit for bit.
///
/// Domain: the only input to `lnWad` in `ExitMath.exitStep` is
/// `ratio = mulDivUp(M, WAD, M − h)`, and `0 < h < M` ⟹ `ratio ≥ 1e18`;
/// the closer the exit is to a full exit, the larger `ratio`; its upper bound is set by uint256 and `M·WAD`.
///
/// 423 sample points, `ratio` covering 1e18 to 8.5e57, in three groups:
///   (1) a stretch right at 1e18 (`+1…+40`, `+k·1e9`, `+k·1e15`): h → 0, ln is tiny and relative error is worst;
///   (2) log-uniform over the whole domain (8 points per decade, 40 decades);
///   (3) the three `ratio` values of a split-exit counterexample (the single exit, and each leg of the 2-way split).
///
/// Comparison: read `(ratio, lnWad(ratio))` on chain, compute the true `ln(ratio/1e18)·1e18` offline with
/// 80-digit `decimal`; shortfall = true value − return value (positive = under-report).
///
/// Readout: under by +1 at 10 points, exact at 368, over by −1 at 45;
/// largest under-report 1.04998…, at `ratio = 15000000000000000000000`; largest over-report −0.0240….
/// ⟹ `EPS_LN` = the under-report bound rounded up = 2 (`src/lib/ExitMath.sol`).
///
/// Why under-reporting matters: it makes `pen = ⌈B·ln/WAD⌉` too low ⟹ splitting an exit could pay less total
/// penalty than a single exit (path independence, WP Ch.1, "1.2 Early Exit and Penalty Pricing"). Guarded by
/// the split tests in `test/unit/ExitSplitNeverCheaper.t.sol` and
/// `test/integration/MarketsExitEdges.t.sol::test_holds_two_way_splitting_is_not_cheaper`.
///
/// ───── Why this file does not pass either way ─────
///
/// It pins `lnWad`'s output at the worst point. Swap the library or change a constant and this test fails at once,
/// and the failure means "the error profile changed; re-measure `EPS_LN` with this file's method".
/// A version that only logs and never asserts cannot do that: it always passes, so it is as good as absent.
contract LnWadErrorBoundTest is TestBase {
    uint256 constant WAD = 1e18;

    /// The measured worst point: `ratio = 1.5e22` (= 15000·WAD).
    uint256 constant WORST_RATIO = 15_000_000_000_000_000_000_000;
    /// `lnWad`'s return value at that point (measured on chain).
    uint256 constant WORST_LNWAD = 9_615_805_480_084_347_117;
    /// Integer part of the true value at that point (offline, 80 decimal digits): 9615805480084347118.04997893…
    /// So the under-report is 1.04997893… ⟹ ⌈⌉ = 2.
    uint256 constant WORST_TRUE_FLOOR = 9_615_805_480_084_347_118;
    /// `EPS_LN` (must match `src/lib/ExitMath.sol`).
    uint256 constant EPS_LN = 2;

    /// Worst point pinned: the return value, the integer part of the true value, and the `EPS_LN` derived from them.
    function test_worst_point_is_pinned() public pure {
        uint256 got = uint256(FixedPointMathLib.lnWad(int256(WORST_RATIO)));
        assertEq(got, WORST_LNWAD, "lnWad output at the worst point changed: re-measure EPS_LN with this file's method");
        // Integer lower bound of the under-report = integer part of the true value − return value; the true value's
        // fractional part 0.04997… makes the actual under-report slightly larger
        assertEq(
            WORST_TRUE_FLOOR - got, 1, unicode"under-report integer part = 1 (fraction 0.04997… takes it above 1)"
        );
        assertEq(EPS_LN, 2, unicode"⌈1.04997…⌉ = 2");
    }

    /// Direction pinned: at the worst point `lnWad` under-reports (return value < true value).
    /// If the direction ever flips (always over-reporting), `EPS_LN` should no longer add a positive amount, and
    /// this test flags it.
    function test_direction_is_under_reporting_at_the_worst_point() public pure {
        uint256 got = uint256(FixedPointMathLib.lnWad(int256(WORST_RATIO)));
        assertTrue(got < WORST_TRUE_FLOOR, "the worst point really is an under-report");
    }

    /// `EPS_LN` is enough: with `EPS_LN` added, the result is no longer below the true value.
    /// Integer criterion: `got + EPS_LN ≥ WORST_TRUE_FLOOR + 1` (the +1 absorbs the true value's fractional part).
    function test_eps_ln_covers_the_worst_shortfall() public pure {
        uint256 got = uint256(FixedPointMathLib.lnWad(int256(WORST_RATIO)));
        assertTrue(
            got + EPS_LN >= WORST_TRUE_FLOOR + 1, "EPS_LN must cover the worst under-report (incl. the true fraction)"
        );
        // Negative control: EPS_LN = 1 is not enough
        assertTrue(got + 1 < WORST_TRUE_FLOOR + 1, "negative control: EPS_LN = 1 is not enough");
    }

    /// Matches the implementation's value: `ExitMath`'s `EPS_LN` is a `private constant` and cannot be read,
    /// so it is checked through behavior: if this file's `EPS_LN` disagrees with the implementation,
    /// `test/integration/MarketsExitEdges.t.sol::test_two_way_costs_exactly_one_wei_more` fails. Only the two
    /// together close the loop.
    function test_three_anchor_ratios_are_pinned() public pure {
        // The three ratios of the split-exit counterexample (single exit, two legs); outputs pinned against
        // library drift
        assertEq(uint256(FixedPointMathLib.lnWad(int256(1_064_050_963_905_861_480))), 62_083_288_180_125_086, "cex one");
        assertEq(
            uint256(FixedPointMathLib.lnWad(int256(1_031_031_677_524_403_780))), 30_559_929_610_736_568, "cex leg1"
        );
        assertEq(
            uint256(FixedPointMathLib.lnWad(int256(1_032_025_481_952_930_740))), 31_523_358_569_388_516, "cex leg2"
        );
        // The ratio shared by MarketsExitCash / RefundOwed / QuoteGuards
        assertEq(uint256(FixedPointMathLib.lnWad(int256(1_333_333_333_333_333_332))), 287_682_072_451_780_926, "cash");
        // The post-sandwich ratio from QuoteGuards
        assertEq(
            uint256(FixedPointMathLib.lnWad(int256(1_011_904_761_904_761_905))), 11_834_457_647_002_839, "sandwich"
        );
    }
}
