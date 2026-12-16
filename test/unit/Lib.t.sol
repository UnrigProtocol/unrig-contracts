// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Windows} from "../../src/lib/Windows.sol";
import {FixedPointMathLib as M} from "../../src/lib/FixedPointMathLib.sol";
import {BadPeriod} from "../../src/interfaces/UnrigErrors.sol";

/// Two things: (1) every Windows window is closed on the left and open on the right, and where checkPeriod
/// reverts; (2) the fixed-point library is not obviously wired wrong (expWad(0)=1, lnWad(1e18)=0, round trip,
/// mulDiv against a naive computation). The library under test is Solady's `FixedPointMathLib` v0.1.26, unmodified.
/// (2) is only a coarse check against calling the wrong function, not a precision acceptance test.
contract LibTest is TestBase {
    uint256 constant S = 1;

    // ----- Windows -----

    /// The left endpoint belongs to this segment, the right endpoint to the next one
    function test_commit_reveal_boundaries() public pure {
        uint256 E = 1_000_000;
        assertFalse(Windows.commitOpen(E + 120 hours - 1, E), "commit left-1");
        assertTrue(Windows.commitOpen(E + 120 hours, E), "commit left");
        assertTrue(Windows.commitOpen(E + 144 hours - 1, E), "commit right-1");
        assertFalse(Windows.commitOpen(E + 144 hours, E), "commit right");

        assertFalse(Windows.revealOpen(E + 144 hours - 1, E), "reveal left-1");
        assertTrue(Windows.revealOpen(E + 144 hours, E), "reveal left");
        assertTrue(Windows.revealOpen(E + 168 hours - 1, E), "reveal right-1");
        assertFalse(Windows.revealOpen(E + 168 hours, E), "reveal right");

        assertEq(Windows.finalAt(E), E + 168 hours, "finalAt");
    }

    function test_govFailed() public pure {
        assertTrue(Windows.govFailed(0, false), "zero votes");
        assertTrue(Windows.govFailed(100, true), "tie");
        assertFalse(Windows.govFailed(100, false), "normal");
    }

    /// Expected values are all literals (Δ = 86400, m = 30), not the library's constants, so a wrong Δ or m in the
    /// library fails here immediately.
    function test_periods() public pure {
        uint256 u0 = 1000;
        assertEq(Windows.per(999, u0), 0, "per below u0");
        assertEq(Windows.per(1000, u0), 0, "per at u0");
        assertEq(Windows.per(1000 + 86_399, u0), 0, "per inside");
        assertEq(Windows.per(1000 + 86_400, u0), 1, "per next");
        assertEq(Windows.bnd(3, u0), 1000 + 3 * 86_400, "bnd");
        assertEq(Windows.lockEnd(2, u0), 1000 + (2 + 1 + 30) * 86_400, "lockEnd");
    }

    /// nowTs + 24h < R ≤ nowTs + 48h
    function test_escrowWindow() public pure {
        uint256 n = 500_000;
        assertFalse(Windows.escrowWindow(n, n + 24 hours), "left closed");
        assertTrue(Windows.escrowWindow(n, n + 24 hours + 1), "left+1");
        assertTrue(Windows.escrowWindow(n, n + 48 hours), "right included");
        assertFalse(Windows.escrowWindow(n, n + 48 hours + 1), "right+1");
    }

    function test_lookback() public pure {
        assertEq(Windows.lookback(72 hours), 0, "at 72h");
        assertEq(Windows.lookback(72 hours + 5), 5, "past 72h");
        assertEq(Windows.lookback(10), 0, "before 72h");
    }

    /// `checkPeriod` reverts when `u0 > 2⁴⁰ − 1 + 168h`.
    /// Positive side: the bound itself and bound − 1 must both pass (without them, a check such as "revert whenever
    /// u0 > 0" would pass this test as well).
    function test_checkPeriod_u0_upper_bound() public {
        uint256 tH = uint256(type(uint40).max) + 168 hours;
        Windows.checkPeriod(0);
        Windows.checkPeriod(tH - 1);
        Windows.checkPeriod(tH); // the bound itself is valid (the check is tH < u0)
        vm.expectRevert(BadPeriod.selector);
        this.callCheckPeriod(tH + 1);
    }

    /// The two constants: Δ = 24 hours (the same 24 hours as each of the commit and reveal phases,
    /// WP Ch.4, "Timeline Overview") and m = 30 (the 30 days in WP Ch.5, "Rewards and Lock Penalties").
    /// Also pins their product at 30 days. The definition of `PERIODS` guarantees this; the test reads that
    /// guarantee back, so breaking the definition of `PERIODS` fails here immediately.
    function test_period_constants() public pure {
        assertEq(Windows.B24, 24 hours, unicode"Δ = 24 hours");
        assertEq(Windows.PERIODS, 30, "m = 30 (the 30 days in WP Ch.5)");
        assertEq(Windows.PERIODS * Windows.B24, 30 days, unicode"m × Δ = 30 days (by the definition of PERIODS)");
        assertEq(Windows.PERIODS * Windows.B24, Windows.B30D, "and equals B30D");
    }

    function callCheckPeriod(uint256 u0) external pure {
        Windows.checkPeriod(u0);
    }

    function test_relNum_shape() public pure {
        // N = B30D·s0Full + (tau − u0)·(s0Act − s0Full) − B24·(s1Act − s1Full); the four balances are all
        // different, so arguments passed in the wrong order give a different number
        uint256 n = Windows.relNum(10_000, 1_000, 500, 700, 300, 400);
        assertEq(n, 2_592_000 * 300 + (10_000 - 1_000) * 200 - 86_400 * 300, "relNum");
    }

    // ----- FixedPointMathLib (coarse check, not a precision acceptance test) -----

    function test_expWad_anchors() public pure {
        assertApproxAbs(M.expWad(0), int256(1e18), 1, "exp(0)");
        // e^1 = 2.718281828459045235
        assertApproxRel(uint256(M.expWad(1e18)), 2718281828459045235, 10, "exp(1)");
        // e^-1 = 0.367879441171442322
        assertApproxRel(uint256(M.expWad(-1e18)), 367879441171442322, 10, "exp(-1)");
        // e^10 = 22026.4657948067165
        assertApproxRel(uint256(M.expWad(10e18)), 22026465794806716516958, 10, "exp(10)");
        assertEq(M.expWad(-50e18), int256(0), "underflow to 0");
    }

    function test_lnWad_anchors() public pure {
        assertApproxAbs(M.lnWad(1e18), int256(0), 1, "ln(1)");
        // ln 2 = 0.693147180559945309
        assertApproxRel(uint256(M.lnWad(2e18)), 693147180559945309, 10, "ln(2)");
        // ln 10 = 2.302585092994045684
        assertApproxRel(uint256(M.lnWad(10e18)), 2302585092994045684, 10, "ln(10)");
        // ln 0.5 = -0.693147180559945309
        assertApproxAbs(M.lnWad(5e17), -693147180559945309, 1e6, "ln(0.5)");
    }

    /// Round trip: ln(exp(x)) ≈ x
    function test_exp_ln_roundtrip() public pure {
        int256[5] memory xs = [int256(1e17), 1e18, 3e18, 7e18, 20e18];
        for (uint256 i = 0; i < xs.length; ++i) {
            int256 back = M.lnWad(M.expWad(xs[i]));
            assertApproxAbs(back, xs[i], 1e9, "ln(exp(x))");
        }
    }

    /// The 256-bit path: computes only when the intermediate product fits in 256 bits, reverts otherwise
    function test_mulDiv_256() public pure {
        assertEq(M.mulDiv(3e18, 4e18, 1e18), 12e18, "simple");
        assertEq(M.mulDiv(type(uint256).max, 1, type(uint256).max), 1, "max/max");
        assertEq(M.mulDiv(0, type(uint256).max, 7), 0, "zero a");
        assertEq(M.mulDivUp(7, 3, 2), 11, "up rounds");
        assertEq(M.mulDivUp(6, 2, 3), 4, "up exact");
        // The real magnitudes in the two penalty steps: M < 2¹²⁴, ln < 2⁶⁷, both within 256 bits
        assertEq(M.mulDivUp(1e24, 1e18, 1e24 - 1e23), 1111111111111111112, "ratio up");
    }

    function test_mulDiv_reverts_div0() public {
        vm.expectRevert();
        this.callMulDiv(1, 1, 0);
    }

    /// The 256-bit path: reverts when the intermediate product overflows, rather than silently returning a wrong number
    function test_mulDiv_reverts_overflow() public {
        vm.expectRevert();
        this.callMulDiv(1 << 128, 1 << 128, 1);
    }

    function test_mulDivUp_reverts_div0() public {
        vm.expectRevert();
        this.callMulDivUp(1, 1, 0);
    }

    function callMulDiv(uint256 a, uint256 b, uint256 d) external pure returns (uint256) {
        return M.mulDiv(a, b, d);
    }

    function callMulDivUp(uint256 a, uint256 b, uint256 d) external pure returns (uint256) {
        return M.mulDivUp(a, b, d);
    }

    /// The 512-bit path: used by both the exit bookkeeping (Dn) and the dividend
    function test_fullMulDiv_512() public pure {
        assertEq(M.fullMulDiv(3e18, 4e18, 1e18), 12e18, "simple");
        uint256 big = type(uint128).max;
        assertEq(M.fullMulDiv(big, big, big), big, "512-bit path");
        assertEq(M.fullMulDiv(type(uint256).max, 5, type(uint256).max), 5, "512-bit path 2");
        // Overflows in 256 bits but not in 512: this is exactly why mulDiv and fullMulDiv must be separate functions
        uint256 a = 1 << 200;
        uint256 b = 1 << 100;
        assertEq(M.fullMulDiv(a, b, 1 << 150), 1 << 150, "no 256-bit overflow");
        assertEq(M.fullMulDivUp(7, 3, 2), 11, "up rounds");
        assertEq(M.fullMulDivUp(6, 2, 3), 4, "up exact");
    }

    function test_fullMulDiv_reverts() public {
        vm.expectRevert();
        this.callFullMulDiv(1, 1, 0);
        // quotient does not fit in 256 bits
        vm.expectRevert();
        this.callFullMulDiv(type(uint256).max, type(uint256).max, 1);
    }

    function callFullMulDiv(uint256 a, uint256 b, uint256 d) external pure returns (uint256) {
        return M.fullMulDiv(a, b, d);
    }

    /// Arithmetic anchor for the positive and negative controls of the exit bookkeeping division. The full controls
    /// have to run on real Markets state (T scaled by `SCALE = 1e36`, the three-level ledger, option aggregates).
    /// This test anchors only that one division, to show the two formulas differ by far more than 1 ulp:
    /// one position key gets 1 wei at t = 0 and 1e24 wei on day 3, then exits 1e24 at the end, leaving 1 wei.
    /// P = 1e24 + 1, h = 1e24, D = 1e24 · 259200 (seconds in 3 days; no SCALE here).
    function test_fullMulDiv_exit_anchor() public pure {
        uint256 P = 1e24 + 1;
        uint256 h = 1e24;
        uint256 D = 1e24 * 259_200;

        // Positive: Dn = fullMulDiv(D, P − h, P), the snapshot product for the remaining 1 wei of principal
        uint256 dn = M.fullMulDiv(D, P - h, P);
        assertEq(dn, 259_199, "Dn = floor(D*(P-h)/P)");

        // Negative: δD = h·⌊D/P⌋ ⇒ the remaining D is 1e24, about 3.9e18x the true value.
        // With only 1 wei of principal left, the `P'·T − D'` term goes negative at once and the option aggregate
        // underflows with it.
        uint256 naiveLeft = D - h * (D / P);
        assertEq(naiveLeft, 1e24, "naive leftover D");
        assertTrue(naiveLeft / dn > 3_000_000_000_000_000_000, "naive is ~4e18x too big");

        // Why this step needs 512 bits: at the upper end of the ranges (`D` ~1e74, `P − h` ~1e37) the product
        // ~1e111 is far past 256 bits, so the 256-bit mulDiv can only revert here.
        uint256 bigD = 1e74;
        uint256 bigP = 1e37;
        assertTrue(bigD > type(uint256).max / (bigP - 1), "D*(P-h) overflows 256 bits");
        assertEq(M.fullMulDiv(bigD, bigP - 1, bigP), 1e74 - 1e37, "512-bit path needed");
    }

    function test_mulDiv_256_cannot_do_exit_book() public {
        vm.expectRevert();
        this.callMulDiv(1e74, 1e37 - 1, 1e37);
    }

    function testFuzz_mulDiv_matches_naive(uint128 a, uint128 b, uint128 d) public pure {
        if (d == 0) return;
        uint256 want = (uint256(a) * uint256(b)) / uint256(d);
        assertEq(M.mulDiv(a, b, d), want, "fuzz mulDiv");
        assertEq(M.fullMulDiv(a, b, d), want, "fuzz fullMulDiv agrees");
    }
}
