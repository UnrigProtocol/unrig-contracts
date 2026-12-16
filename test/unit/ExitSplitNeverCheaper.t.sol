// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {ExitMath, ExitIn, ExitOut} from "../../src/lib/ExitMath.sol";

/// Counterexample test for path independence (WP Ch.1, "1.2 Early Exit and Penalty Pricing").
///
/// The whitepaper says the total penalty does not depend on how an exit is split: exiting once, in ten parts, or
/// from ten addresses all pay the same total penalty. On the exit path's domain `lnWad` under-reports by up to
/// 1.04998… (423 sample points, ratio 1e18 to 8.5e57). The shortfall leaks through whenever the round-up in
/// `pen = ⌈B·ln/WAD⌉` cannot absorb it and `EPS_LN` does not cover it.
///
/// This test runs `ExitMath.exitStep` directly on these parameters (a pure library, without deploying the eleven
/// contracts: what it pins is the arithmetic, not the wiring).
///
/// It must fail with `EPS_LN = 1` and pass with `EPS_LN ≥ 2`.
contract ExitSplitNeverCheaperTest is TestBase {
    uint256 constant W = 193_661_362_747_690_466_312_229;
    uint256 constant B = 755_950_696_670_892_622_126_140;
    uint256 constant H = 57_162_269_294_999_316_480_599;

    function _pen(uint256 m, uint256 w, uint256 h) internal pure returns (uint256) {
        // `res` / `pp` only affect the three reservation terms, not the penalty; large enough that nothing clamps to 0
        ExitOut memory o = ExitMath.exitStep(ExitIn({M: m, W: w, h: h, res: 1e30, pp: 1e30}));
        return o.penalty;
    }

    /// Exiting `H` at once vs split into `H/2 + (H − H/2)`: the split must not pay a lower total penalty.
    function test_splitting_H_into_two_is_never_cheaper() public pure {
        uint256 M = W + B;

        uint256 oneShot = _pen(M, W, H);

        uint256 h1 = H / 2;
        uint256 p1 = _pen(M, W, h1);
        // Second exit: both the own side and the whole market drop by the first h (every partial exit lowers the
        // option's probability, WP Ch.1, "1.2 Early Exit and Penalty Pricing")
        uint256 M2 = M - h1;
        uint256 W2 = W - h1;
        uint256 h2 = H - h1;
        uint256 p2 = _pen(M2, W2, h2);

        assertTrue(oneShot > 0 && p1 > 0 && p2 > 0, "precondition: all three penalties are nonzero");
        assertTrue(
            p1 + p2 >= oneShot,
            "path independence: two exits must not pay less in total than one (else splitting is profitable)"
        );
    }

    /// Ten exits (the whitepaper's example names ten exits explicitly).
    function test_splitting_H_into_ten_is_never_cheaper() public pure {
        uint256 M = W + B;
        uint256 oneShot = _pen(M, W, H);

        uint256 m = M;
        uint256 w = W;
        uint256 left = H;
        uint256 sum;
        for (uint256 i = 0; i < 10; ++i) {
            uint256 h = i == 9 ? left : H / 10;
            sum += _pen(m, w, h);
            m -= h;
            w -= h;
            left -= h;
        }
        assertEq(left, 0, "precondition: the ten exits add up to exactly H");
        assertTrue(sum >= oneShot, "path independence: ten exits must not pay less in total than one");
    }

    /// Precondition check: these parameters really fall on the under-reporting side; otherwise the tests above
    /// would pass either way. Logs the gap itself.
    function test_report_the_gap() public pure {
        uint256 M = W + B;
        uint256 oneShot = _pen(M, W, H);
        uint256 h1 = H / 2;
        uint256 p1 = _pen(M, W, h1);
        uint256 p2 = _pen(M - h1, W - h1, H - h1);
        log("oneShot", oneShot);
        log("split2 ", p1 + p2);
        if (p1 + p2 >= oneShot) {
            log("split2-oneShot(>=0)", p1 + p2 - oneShot);
        } else {
            log("CHEAPER_BY", oneShot - (p1 + p2));
        }
    }
}
