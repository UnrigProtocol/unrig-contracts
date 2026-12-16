// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {PayIn, PayOut} from "../../src/interfaces/UnrigTypes.sol";

/// Three edge cases of exit pricing: `min(h, ·)`, `B == 0`, and splitting an exit is not cheaper
/// (WP Ch.1, "1.2 Early Exit and Penalty Pricing").
///
/// The pricing steps of `ExitMath.exitStep`, referred to below as the ratio, ln and penalty steps:
///   ratio = ⌈M·WAD/(M−h)⌉,  ln = lnWad(ratio) + EPS_LN,  pen = min(h, ⌈B·ln/WAD⌉)
///
/// ───── The three edge cases ─────
/// `MarketsExitCash.t.sol` covers the main exit path (a single partial exit, received = h − penalty).
/// This file tests the three cases behind it:
///
///   (1) `if (pen > x.h) pen = x.h;` in `ExitMath.exitStep`: min, not require.
///       Without it a dust exit reverts as a whole (`h − pen` underflows), which adds a "cannot exit" rule
///       that the whitepaper does not have.
///   (2) The `if (b == 0)` branch in `ExitMath.exitStep`.
///       When only one option in the market holds money (`h == W == M`), the whitepaper's `B·ln(M/(M−h))` is
///       always 0, so `penalty == 0`, and `M − h == 0` must not be divided by. Without this branch,
///       `mulDivUp(·,·,0)` reverts.
///   (3) The whitepaper says exiting at once, in ten steps, or from ten addresses gives the same total penalty.
///       Quantified here as: each of n legs is ≥ its exact value, the difference is
///       ≤ n × (⌈B·EPS_LN/WAD⌉ + 2) wei, and the direction is that splitting costs more.
///
/// ───── Where the expected values come from (computed offline, not read from the implementation) ─────
/// Every `*_EXP` below was computed offline step by step (ratio → ln → penalty) in integer arithmetic, along two
/// separate routes (same method as `_zwExp()` in `Settlement.t.sol` and `MarketsAccrual.t.sol`):
///   (A) Solady's `lnWad` fixed-point polynomial rewritten line by line as Python integer arithmetic → the
///       hard-coded constants below;
///   (B) the true `ln` at 80 digits with `decimal` → the exact-value band from the whitepaper formula
///       `[⌈exact⌉, ⌈exact + B·EPS_LN/WAD⌉]`; the (A) results must fall inside it (see the precondition tests).
/// Neither route calls or reads any contract.
///
/// ───── Why every assertion here captures success or failure first, then compares numbers ─────
/// The defective versions of (1) and (2) revert (underflow / division by zero). Calling `markets.exit(...)`
/// directly would make the whole test die on the revert, and failing by crashing does not count as catching
/// the defect. So this file captures the outcome with `_quote()` / `_tryExit()`: on a failed call the return
/// value becomes the sentinel `type(uint256).max`, which is then compared with the offline constant via `assertEq`.
/// The defective version thus fails on a value assertion (`115792089…` != `1`), not on a panic.
/// The sentinel is `max` on purpose: it differs from every expected value here (0, 1, h, penalty amounts),
/// so no assertion can be fooled by "revert → zero return value → happens to equal the expected 0".
///
/// ───── One assertion per test ─────
/// Each `test_` has exactly one assertion that catches the defect; non-degeneracy preconditions get their own
/// tests, and a precondition assertion does not by itself catch the defect.
contract MarketsExitEdgesTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant DAVE = address(0xDA7E);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant WAD = 1e18;
    /// `EPS_LN` of the ln step (the most lnWad can fall below the exact value).
    /// Hard-coded here, not read from the contract: the bound term is computed from it, so this file owns the value.
    uint256 constant EPS_LN_EXP = 2;
    /// Sentinel for a failed call: differs from every expected value in this file
    uint256 constant SENTINEL = type(uint256).max;

    // ══════════════════════════════════════════════════════════════════════
    // (1) Dust exit: the rounded-up penalty really exceeds h (the only place min takes effect)
    // ══════════════════════════════════════════════════════════════════════
    //
    // The exact value is always < h, so min only absorbs rounding. Conversely, min only acts when the rounding
    // outweighs h itself, i.e. a dust exit with h down at 1 wei. A 1 wei vs 1 wei example only reaches
    // `pen == h`, leaving the `>` branch unexercised. The numbers below are the smallest class of fixture, found
    // by an offline sweep, that really reaches `pen > h`:
    //
    //   W = 1 wei (the exiter is the only money on this option), B = 10000000001 wei, M = W + B, h = W = 1
    //   ratio = ⌈10000000002·1e18 / 10000000001⌉ = 1000000000100000000
    //   ln    = lnWad(ratio) + EPS_LN = 100000000 + 2 = 100000002
    //   pen   = ⌈10000000001 · 100000002 / 1e18⌉ = 2      ← 2 > h = 1
    //   penalty = min(h, 2) = 1, net = h − 1 = 0
    //
    // The exact whitepaper value `B·ln(M/(M−h))` = 0.99999999995… < h = 1, so these 2 wei come entirely from
    // the round-ups in the ratio, ln and penalty steps, and that is exactly what `min` absorbs.
    uint256 constant BUY_DUST_W = 1;
    uint256 constant BUY_DUST_B = 10_000_000_001;
    uint256 constant M_DUST = 10_000_000_002;
    uint256 constant H_DUST = 1;
    uint256 constant RATIO_DUST = 1_000_000_000_100_000_000;
    /// lnWad(RATIO_DUST) = 100_000_000, plus EPS_LN = 2 (`ExitMath.EPS_LN` is private, so the value is written out;
    /// it must stay equal to 100_000_000 + EPS_LN_EXP)
    uint256 constant LN_DUST = 100_000_002;
    /// `⌈B·ln/WAD⌉` before the cap
    uint256 constant PEN_RAW_DUST = 2;
    /// After the cap: `min(h, 2)`
    uint256 constant PEN_DUST_EXP = 1;
    uint256 constant NET_DUST_EXP = 0;

    // ══════════════════════════════════════════════════════════════════════
    // (2) `B == 0`: only one option in the market holds money, and the exit takes all of it (h == W == M)
    // ══════════════════════════════════════════════════════════════════════
    //
    // In the whitepaper's `B·ln(M/(M−h))`, `B = M − W = 0` → penalty is always 0 and net proceeds = h.
    // Also `M − h == 0`: the `if (b == 0)` branch is also the division-by-zero guard (the ratio step's
    // `mulDivUp(M, WAD, M − h)` has a zero denominator here).
    // The amount has an odd tail so the fixture does not degenerate into a whole number of WAD.
    uint256 constant BUY_SOLO = 250_000_000_000_000_000_991;

    // ══════════════════════════════════════════════════════════════════════
    // (3) Splitting an exit is not cheaper (WP Ch.1, "1.2 Early Exit and Penalty Pricing")
    // ══════════════════════════════════════════════════════════════════════
    //
    // Same fixture numbers as `MarketsExitCash.t.sol` (`B` has a 1207 wei tail, so neither ⌈⌉ is a no-op).
    //   W = 100e18 (all of the exiter's money), B = 300e18 + 1207, M = W + B, H = 100e18
    //
    // One shot: ratio = 1333333333333333332
    //           penalty = ⌈B·ln/WAD⌉ = `ONE_PEN_EXP`
    //
    // Ten legs (10e18 each): B stays constant (only the exiter's W shrinks), M drops by 10e18 per leg,
    // so leg k = `⌈B·(lnWad(⌈M_k·WAD/(M_k − 10e18)⌉) + EPS_LN)/WAD⌉`, M_k = M − 10e18·(k−1):
    //   total = `SPLIT10_PEN_EXP`
    //
    // Over the reals, path independence is an exact identity (telescoping sum):
    //   Σ_k B·ln(M_k / M_{k+1}) = B·ln(M_1 / M_11) = B·ln(M/(M−H))
    // The exact value is the same number for both routes, 86304621735534278277.2479…; all the difference is
    // rounding.
    uint256 constant BUY_SPLIT_W = 100e18;
    uint256 constant BUY_SPLIT_B = 300_000_000_000_000_001_207;
    uint256 constant H_ONE = 100e18;
    uint256 constant LEG = 10e18;
    uint256 constant LEGS = 10;

    /// Warning: these two constants depend on this implementation's `lnWad`.
    /// They were computed by rewriting `lnWad`'s fixed-point polynomial line by line in Python and then running
    /// the ratio → penalty steps, so they trace back to the implementation, not the whitepaper: if lnWad is
    /// replaced, these tests fail together even with a fully correct implementation and must be recomputed
    /// (an intentional tripwire). They guard the rounding direction of the ratio and penalty steps, not numeric
    /// precision itself. `TRUE_CEIL_TOTAL` and `_trueCeilLeg()` in this file are not affected: those are computed
    /// at 90 digits with `decimal` from the whitepaper's true `ln`, independent of the implementation.
    uint256 constant ONE_PEN_EXP = 86_304_621_735_534_278_748;
    uint256 constant SPLIT10_PEN_EXP = 86_304_621_735_534_284_154;

    /// Ceiling of the exact whitepaper value after the telescoping sum: the one lower bound shared by the one-shot
    /// exit and the ten-leg split
    uint256 constant TRUE_CEIL_TOTAL = 86_304_621_735_534_278_278;
    /// `⌈B·EPS_LN/WAD⌉` (the per-leg bound term of the penalty step)
    uint256 constant CEIL_B_EPS = 601;

    /// Per-leg ceiling of the exact whitepaper value (computed offline at 80 digits with `decimal`; used for
    /// "each leg ≥ its exact value")
    function _trueCeilLeg() internal pure returns (uint256[10] memory t) {
        t[0] = 7_595_342_395_286_962_629;
        t[1] = 7_792_645_920_978_197_414;
        t[2] = 8_000_474_124_648_397_524;
        t[3] = 8_219_692_256_434_332_829;
        t[4] = 8_451_263_090_008_896_581;
        t[5] = 8_696_261_061_975_687_017;
        t[6] = 8_955_888_944_904_346_267;
        t[7] = 9_231_497_600_026_106_515;
        t[8] = 9_524_609_494_374_090_349;
        t[9] = 9_836_946_846_897_261_156;
    }

    // ═══════════════════════════════════════════════════════════════════════
    // (4) Path-independence counterexample fixture: `n = 2` with a large `B`
    // ═══════════════════════════════════════════════════════════════════════
    //
    // These numbers were found by fuzzing the pure arithmetic of the ratio → ln → penalty steps of `_exitStep`,
    // then reproduced on the live deployment (13 contracts, through `markets.exit`). Two markets with
    // identical parameters: one exits `H` at once, the other in two legs, `H/2` and `H − H/2`.
    //
    // Over the reals, path independence (WP Ch.1, "1.2 Early Exit and Penalty Pricing") is a telescoping identity
    // (the exact values of the two routes are equal, checked at 90 digits with decimal:
    //   B·ln(M/(M−h1)) + B·ln((M−h1)/(M−H)) − B·ln(M/(M−H)) = −2.9e−96, i.e. 0),
    // and the penalty step's directed round-up plus `EPS_LN` is there to force the direction to "splitting costs
    // more".
    address constant EVE = address(0xE4E);
    uint256 constant CEX_W = 193_661_362_747_690_466_312_229;
    uint256 constant CEX_B = 755_950_696_670_892_622_126_140;
    uint256 constant CEX_H = 57_162_269_294_999_316_480_599;
    uint256 constant CEX_M = 949_612_059_418_583_088_438_369;

    /// Ceiling of the exact whitepaper value `⌈B·ln(M/(M−H))⌉`, computed offline at 120 digits with `decimal`,
    /// independent of the implementation (no lnWad). The one lower bound shared by both routes.
    uint256 constant CEX_TRUE_CEIL = 46_931_904_951_385_351_543_941;

    /// Warning: the three constants below are measured under this implementation's lnWad (same basis as
    /// ONE_PEN_EXP, implementation-dependent).
    uint256 constant CEX_ONE_EXP = 46_931_904_951_385_353_638_039;
    uint256 constant CEX_TWO_EXP = 46_931_904_951_385_353_638_040;
    /// Two legs − one shot = +1 wei (splitting costs 1 wei more).
    uint256 constant CEX_SPLIT_EXTRA = 1;

    uint40 START;
    uint40 END;
    uint256 midDust;
    uint256 midSolo;
    uint256 midOne;
    uint256 midSplit;
    uint256 midAddr;
    uint256 midCexOne;
    uint256 midCexTwo;
    address[10] TEN;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        fund(BOB);
        fund(CAROL);
        fund(DAVE);
        fund(EVE);
        for (uint256 k = 0; k < LEGS; ++k) {
            TEN[k] = address(uint160(0xA0000 + k));
            fund(TEN[k]);
        }

        START = uint40(T0);
        END = uint40(T0 + 365 days);

        // (1) Dust market: 1 wei against 10000000001 wei
        midDust = createMarket(CREATOR, 0, START, END, 3);
        vm.prank(BOB);
        markets.buyIn(midDust, 0, BUY_DUST_W, address(0), PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(midDust, 1, BUY_DUST_B, address(0), PayIn.STABLE);

        // (2) Solo market: only option 0 holds money
        midSolo = createMarket(CREATOR, 0, START, END, 3);
        vm.prank(DAVE);
        markets.buyIn(midSolo, 0, BUY_SOLO, address(0), PayIn.STABLE);

        // (3) Three identical markets: one shot / ten exits from one address / one exit from each of ten addresses
        midOne = createMarket(CREATOR, 0, START, END, 3);
        vm.prank(BOB);
        markets.buyIn(midOne, 0, BUY_SPLIT_W, address(0), PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(midOne, 1, BUY_SPLIT_B, address(0), PayIn.STABLE);

        midSplit = createMarket(CREATOR, 0, START, END, 3);
        vm.prank(BOB);
        markets.buyIn(midSplit, 0, BUY_SPLIT_W, address(0), PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(midSplit, 1, BUY_SPLIT_B, address(0), PayIn.STABLE);

        midAddr = createMarket(CREATOR, 0, START, END, 3);
        for (uint256 k = 0; k < LEGS; ++k) {
            vm.prank(TEN[k]);
            markets.buyIn(midAddr, 0, LEG, address(0), PayIn.STABLE);
        }
        vm.prank(CAROL);
        markets.buyIn(midAddr, 1, BUY_SPLIT_B, address(0), PayIn.STABLE);

        // (4) Path-independence counterexample: two identical markets, one exits at once, the other in two legs
        midCexOne = createMarket(CREATOR, 0, START, END, 3);
        vm.prank(EVE);
        markets.buyIn(midCexOne, 0, CEX_W, address(0), PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(midCexOne, 1, CEX_B, address(0), PayIn.STABLE);

        midCexTwo = createMarket(CREATOR, 0, START, END, 3);
        vm.prank(EVE);
        markets.buyIn(midCexTwo, 0, CEX_W, address(0), PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(midCexTwo, 1, CEX_B, address(0), PayIn.STABLE);

        // Wait a few days before exiting so T / G are actually moving; otherwise the file only covers the
        // degenerate buy-and-exit-in-the-same-block path
        vm.warp(T0 + 5 days);
    }

    // ══════════════ Two wrappers that capture success or failure (see "Why" in the file header) ══════════════

    /// `quoteExit` quote; on a failed call returns the sentinel instead of swallowing the revert as 0
    function _quote(uint256 mid_, address who, uint256 h)
        internal
        view
        returns (bool ok, uint256 penalty, uint256 net)
    {
        (bool s, bytes memory ret) = address(markets)
            .staticcall(abi.encodeWithSelector(markets.quoteExit.selector, mid_, who, uint8(0), uint32(0), h));
        if (!s || ret.length != 128) return (false, SENTINEL, SENTINEL);
        (, uint256 p, uint256 n,) = abi.decode(ret, (uint8, uint256, uint256, uint256));
        return (true, p, n);
    }

    /// Performs a real exit; on revert only sets `ok` to false and the test keeps running
    function _tryExit(address who, uint256 mid_, uint256 h) internal returns (bool ok) {
        vm.prank(who);
        (ok,) = address(markets)
            .call(
                abi.encodeWithSelector(
                    markets.exit.selector, mid_, uint8(0), uint32(0), h, uint256(0), PayOut(false, false)
                )
            );
    }

    function _pool(uint256 mid_) internal view returns (uint256) {
        return markets.marketView(mid_).penaltyPool;
    }

    // ══════════════════════════════════════════════════════════════════════
    // (1) min(h, ·): preconditions
    // ══════════════════════════════════════════════════════════════════════

    /// The dust fixture is the one the constants assume. If this test fails, the expected values of the (1)
    /// tests are all void. B = M − W (WP Ch.1, "1.2 Early Exit and Penalty Pricing").
    function test_premise_dust_fixture_is_one_wei_against_ten_billion() public view {
        assertEq(markets.marketView(midDust).totalPrincipal, M_DUST, "precondition: M = 10000000002");
        assertEq(
            markets.optionView(midDust, 0).W,
            BUY_DUST_W,
            unicode"precondition: W₀ = 1 wei (the exiter is the only money on this side)"
        );
        assertEq(markets.positionView(midDust, BOB, 0, 0).P, H_DUST, "precondition: BOB's position is 1 wei");
        assertEq(M_DUST - BUY_DUST_W, BUY_DUST_B, unicode"precondition: B = M − W = 10000000001");
    }

    /// Precondition: `min` really takes effect on this fixture: before the cap, `⌈B·ln/WAD⌉` is 2, strictly
    /// greater than h = 1. All three steps (ratio → ln → penalty) were computed offline (`ratio` and `ln` are in
    /// the file header); this test only recomputes the penalty step from the constants, to show `PEN_RAW_DUST`
    /// is not arbitrary. If `BUY_DUST_B` is ever made smaller, `pen` drops back to 1 = h, the `>` branch goes
    /// unexercised again, and this test fails first.
    function test_premise_dust_raw_penalty_really_exceeds_h() public pure {
        assertEq((BUY_DUST_B * LN_DUST + WAD - 1) / WAD, PEN_RAW_DUST, unicode"precondition: ⌈B·ln/WAD⌉ = 2");
        assertTrue(PEN_RAW_DUST > H_DUST, "precondition: uncapped penalty 2 wei > h = 1 wei, min is not a no-op");
        assertEq(
            RATIO_DUST,
            (M_DUST * WAD + (M_DUST - H_DUST) - 1) / (M_DUST - H_DUST),
            "precondition: the ratio step is self-consistent"
        );
    }

    // ══════════════════════════════════════════════════════════════════════
    // (1) min(h, ·): four tests that catch the defect (one assertion each)
    // ══════════════════════════════════════════════════════════════════════

    /// A dust exit must go through (`min`, not `require`).
    /// Without `if (pen > x.h) pen = x.h;`, `x.h − pen` = `1 − 2` underflows and the whole call reverts,
    /// which adds a "cannot exit" rule to the whitepaper. This test measures success itself; the outcome is
    /// captured before asserting, so it fails on a state assertion, not on a panic.
    function test_dust_exit_must_settle_not_revert() public {
        assertTrue(_tryExit(BOB, midDust, H_DUST), "dust exit must go through (min, not require)");
    }

    /// The penalty is capped at h: the quoted `penalty` is 1 wei, not the uncapped 2 wei.
    function test_dust_penalty_is_clamped_down_to_h() public view {
        (, uint256 penalty,) = _quote(midDust, BOB, H_DUST);
        assertEq(penalty, PEN_DUST_EXP, unicode"penalty = min(h, ⌈B·ln/WAD⌉) = h = 1 wei: capped at h");
    }

    /// Net proceeds are exactly 0.
    /// Kept separate from the test above: a cap in the wrong direction (e.g. `pen = 0`) fails both the penalty
    /// test and this one, each showing its own problem.
    function test_dust_net_is_exactly_zero() public view {
        (,, uint256 net) = _quote(midDust, BOB, H_DUST);
        assertEq(net, NET_DUST_EXP, unicode"net proceeds = h − min(h, pen) = 0");
    }

    /// The penalty pool grows by only 1 wei (= h), not 2 wei.
    /// This test measures on-chain state, not the quote: quote and execution share the same code (`_quoteStep`
    /// and `_exitAdvance` both run `_exitStep`), so asserting only on the quote would let "both sides wrong, still
    /// equal to the wei" slip through.
    function test_dust_penalty_pool_grows_by_exactly_h() public {
        uint256 p0 = _pool(midDust);
        _tryExit(BOB, midDust, H_DUST);
        assertEq(
            _pool(midDust) - p0,
            PEN_DUST_EXP,
            "penalty pool delta = h = 1 wei (one extra wei would be charged out of nothing)"
        );
    }

    /// The position is really closed: the dust exit is not a silent no-op; the 1 wei of principal did leave
    /// the books.
    function test_dust_exit_closes_the_position() public {
        _tryExit(BOB, midDust, H_DUST);
        assertEq(markets.positionView(midDust, BOB, 0, 0).P, 0, "position is zero after the exit");
    }

    // ══════════════════════════════════════════════════════════════════════
    // (2) B == 0: precondition + four tests that catch the defect
    // ══════════════════════════════════════════════════════════════════════

    /// The solo fixture really has `h == W == M` (the only way into the `B == 0` branch).
    /// B = M − W (WP Ch.1, "1.2 Early Exit and Penalty Pricing").
    function test_premise_solo_market_has_all_money_on_one_option() public view {
        assertEq(markets.marketView(midSolo).totalPrincipal, BUY_SOLO, "precondition: M = the single principal");
        assertEq(markets.optionView(midSolo, 0).W, BUY_SOLO, unicode"precondition: W₀ == M → B = M − W = 0");
        assertEq(markets.optionView(midSolo, 1).W, 0, "precondition: nobody bought option 1");
        assertEq(markets.positionView(midSolo, DAVE, 0, 0).P, BUY_SOLO, "precondition: DAVE holds everything");
    }

    /// With `B == 0` the penalty is always 0 (`B·ln(…)` in WP Ch.1, "1.2 Early Exit and Penalty Pricing", is
    /// always 0).
    function test_solo_penalty_is_zero() public view {
        (, uint256 penalty,) = _quote(midSolo, DAVE, BUY_SOLO);
        assertEq(penalty, 0, unicode"B == 0 ⇒ penalty == 0");
    }

    /// Net proceeds are the full amount (`net == h`; WP Ch.1, "1.2 Early Exit and Penalty Pricing").
    function test_solo_net_is_the_whole_stake() public view {
        (,, uint256 net) = _quote(midSolo, DAVE, BUY_SOLO);
        assertEq(net, BUY_SOLO, unicode"B == 0 ⇒ net == h");
    }

    /// `h == W == M` must not divide by zero (`if (b == 0)` is also the guard for `M − h == 0`).
    /// Without this branch `mulDivUp(M, WAD, 0)` reverts; the outcome is captured before asserting, so the test
    /// fails on a state assertion.
    function test_solo_full_exit_does_not_divide_by_zero() public {
        assertTrue(_tryExit(DAVE, midSolo, BUY_SOLO), "h == W == M must exit, no div-by-zero revert");
    }

    /// The full amount is really received: measured as the settlement-asset balance change across the exit, not
    /// the quote. Writing `r.net = x.h` as anything else (e.g. 0) fails this assertion.
    function test_solo_exiter_receives_the_whole_stake_in_cash() public {
        uint256 b0 = stable.balanceOf(DAVE);
        _tryExit(DAVE, midSolo, BUY_SOLO);
        assertEq(stable.balanceOf(DAVE) - b0, BUY_SOLO, "received = h (B == 0, not a single wei of penalty)");
    }

    /// Not a single wei enters the penalty pool (separate from "full amount received": booking it on both sides
    /// would be a double spend).
    function test_solo_penalty_pool_stays_empty() public {
        _tryExit(DAVE, midSolo, BUY_SOLO);
        assertEq(_pool(midSolo), 0, "a B == 0 market's penalty pool stays empty");
    }

    // ══════════════════════════════════════════════════════════════════════
    // (3) Splitting is not cheaper: preconditions
    // ══════════════════════════════════════════════════════════════════════

    /// The three identical markets start with the same principal distribution (otherwise comparing splits is
    /// meaningless).
    function test_premise_three_split_markets_start_identical() public view {
        assertEq(markets.optionView(midOne, 0).W, BUY_SPLIT_W, unicode"precondition: one-shot market W₀ = 100e18");
        assertEq(markets.optionView(midSplit, 0).W, BUY_SPLIT_W, unicode"precondition: ten-exit market W₀ = 100e18");
        assertEq(
            markets.optionView(midAddr, 0).W,
            BUY_SPLIT_W,
            unicode"precondition: ten-address market W₀ = 100e18 (10 × 10e18)"
        );
        assertEq(
            markets.marketView(midOne).totalPrincipal,
            BUY_SPLIT_W + BUY_SPLIT_B,
            "precondition: M = W + B = 400000000000000001207"
        );
    }

    /// Precondition: neither ⌈⌉ is a no-op, and the bound term is computed from `EPS_LN`.
    /// With `B` a whole multiple of WAD, `b·ln % WAD == 0`, the penalty step's round-up always equals rounding
    /// down, and the whole split comparison degenerates together.
    function test_premise_rounding_and_the_bound_term_are_live() public pure {
        // 287_682_072_451_780_927 is lnWad(1333333333333333332) + 1, the one-shot exit's ln step if EPS_LN were 1
        // (with EPS_LN = 2 it is ...928). The precondition only needs B times the ln step not to be a whole
        // multiple of WAD, which holds for ...926, ...927 and ...928 alike. Like ONE_PEN_EXP, the value depends on
        // the lnWad implementation (see the note there).
        assertTrue((BUY_SPLIT_B * 287_682_072_451_780_927) % WAD != 0, unicode"precondition: penalty-step ⌈⌉ live");
        assertEq(
            (BUY_SPLIT_B * EPS_LN_EXP + WAD - 1) / WAD, CEIL_B_EPS, unicode"precondition: ⌈B·EPS_LN/WAD⌉ = 601"
        );
    }

    // ══════════════════════════════════════════════════════════════════════
    // (3) Splitting is not cheaper: six tests that catch the defect
    // ══════════════════════════════════════════════════════════════════════

    /// Exits in ten legs (same address, same key) and returns each leg's penalty (the per-leg penalty pool delta)
    function _splitTenSameAddress() internal returns (uint256[10] memory legs, uint256 total) {
        uint256 p0 = _pool(midSplit);
        for (uint256 k = 0; k < LEGS; ++k) {
            uint256 before = _pool(midSplit);
            _tryExit(BOB, midSplit, LEG);
            legs[k] = _pool(midSplit) - before;
        }
        total = _pool(midSplit) - p0;
    }

    /// Each of ten addresses exits its own 10e18 once
    function _splitTenAddresses() internal returns (uint256 total) {
        uint256 p0 = _pool(midAddr);
        for (uint256 k = 0; k < LEGS; ++k) {
            _tryExit(TEN[k], midAddr, LEG);
        }
        total = _pool(midAddr) - p0;
    }

    /// The one-shot penalty == the offline value (the baseline for comparison; it includes the rounding direction
    /// of all three steps). An equality assertion, not an inequality: reversing a rounding direction
    /// (`mulDivUp` → `mulDiv`) only makes it 1 wei smaller, which a `≤`-style assertion alone cannot pin.
    function test_one_shot_penalty_equals_the_spec_value() public {
        uint256 p0 = _pool(midOne);
        _tryExit(BOB, midOne, H_ONE);
        assertEq(
            _pool(midOne) - p0,
            ONE_PEN_EXP,
            unicode"one-shot penalty = ⌈B·(lnWad(⌈M·WAD/(M−h)⌉)+EPS_LN)/WAD⌉"
        );
    }

    /// The ten-exit total penalty == the offline value (the sum of the ten legs computed one by one).
    /// Also an equality assertion: rounding the penalty step down makes this 10 wei smaller, rounding the ratio
    /// step down makes it 3000 wei smaller, and both fail here.
    function test_ten_way_split_total_equals_the_spec_value() public {
        (, uint256 total) = _splitTenSameAddress();
        assertEq(total, SPLIT10_PEN_EXP, "ten-exit total penalty = sum of the ten legs computed one by one");
    }

    /// With ten addresses instead, the total penalty is the same number (the third exit pattern the whitepaper
    /// names; WP Ch.1, "1.2 Early Exit and Penalty Pricing").
    function test_ten_addresses_total_equals_the_spec_value() public {
        assertEq(_splitTenAddresses(), SPLIT10_PEN_EXP, "ten addresses exit once each: total penalty = the same value");
    }

    /// Every leg is at least its own exact whitepaper value ("each ≥ its exact value";
    /// WP Ch.1, "1.2 Early Exit and Penalty Pricing").
    /// The ten lower bounds come from the true `ln` at 80 digits with `decimal`, rounded up, fully independent of
    /// the fixed-point route: the fixed-point value of each leg is 400–800 wei above the exact value (the
    /// `⌈B·EPS_LN/WAD⌉ = 601` term), and not a single leg may fall below.
    /// One assertion (the same property measured on each of the ten legs), one test.
    function test_every_split_leg_is_at_least_its_exact_value() public {
        (uint256[10] memory legs,) = _splitTenSameAddress();
        uint256[10] memory lo = _trueCeilLeg();
        for (uint256 k = 0; k < LEGS; ++k) {
            assertGe(legs[k], lo[k], "every leg's penalty >= the ceiling of that leg's exact value");
        }
    }

    /// The one-shot exit and the ten-leg split share the same exact lower bound (over the reals, path independence
    /// is a telescoping identity; WP Ch.1, "1.2 Early Exit and Penalty Pricing"), and the measured penalty of both
    /// routes must not fall below it. This test uses the one bound shared by both routes, not a same-source
    /// difference like "read path A == read path B".
    function test_both_routes_clear_the_same_whitepaper_floor() public {
        uint256 p0 = _pool(midOne);
        _tryExit(BOB, midOne, H_ONE);
        uint256 one = _pool(midOne) - p0;
        (, uint256 total) = _splitTenSameAddress();
        assertGe(
            one < total ? one : total,
            TRUE_CEIL_TOTAL,
            unicode"path independence: both routes' penalty ≥ ceil of B·ln(M/(M−H))"
        );
    }

    // ══════════════════════════════════════════════════════════════════════
    // (4) Path-independence counterexample fixture (seven tests)
    // ══════════════════════════════════════════════════════════════════════

    /// Exits `CEX_H` at once and returns the penalty pool delta
    function _cexOneShot() internal returns (uint256) {
        uint256 p0 = _pool(midCexOne);
        _tryExit(EVE, midCexOne, CEX_H);
        return _pool(midCexOne) - p0;
    }

    /// Exits the same `CEX_H` in two legs and returns the penalty pool delta
    function _cexTwoLegs() internal returns (uint256) {
        uint256 p0 = _pool(midCexTwo);
        _tryExit(EVE, midCexTwo, CEX_H / 2);
        _tryExit(EVE, midCexTwo, CEX_H - CEX_H / 2);
        return _pool(midCexTwo) - p0;
    }

    /// Precondition: the counterexample fixture is the one the constants describe (both markets have identical
    /// parameters).
    function test_premise_the_two_counterexample_markets_start_identical() public view {
        assertEq(markets.marketView(midCexOne).totalPrincipal, CEX_M, "precondition: one-shot market M = W + B");
        assertEq(markets.marketView(midCexTwo).totalPrincipal, CEX_M, "precondition: two-leg market M = W + B");
    }

    /// Precondition: the exiting side's principal is also the same in both markets (the only difference is how
    /// the exit is made).
    function test_premise_the_two_counterexample_markets_share_the_same_W() public view {
        assertEq(markets.optionView(midCexOne, 0).W, CEX_W, unicode"precondition: one-shot market W₀ = CEX_W");
        assertEq(markets.optionView(midCexTwo, 0).W, CEX_W, unicode"precondition: two-leg market W₀ = CEX_W");
    }

    /// Precondition: the two legs add up to exactly `CEX_H` and both are nonzero (otherwise nothing was split).
    function test_premise_the_two_legs_add_up_to_the_same_amount() public pure {
        assertEq(CEX_H / 2 + (CEX_H - CEX_H / 2), CEX_H, "precondition: h1 + h2 == H");
        assertTrue(CEX_H / 2 > 0, "precondition: first leg nonzero");
    }

    /// Precondition: the one-shot exit still clears the exact whitepaper floor
    /// (WP Ch.1, "1.2 Early Exit and Penalty Pricing"; computed offline at 120 digits with `decimal`, no lnWad).
    function test_premise_the_one_shot_route_still_clears_the_exact_floor() public {
        assertGe(_cexOneShot(), CEX_TRUE_CEIL, unicode"one shot ≥ ⌈B·ln(M/(M−H))⌉");
    }

    /// Precondition: the two-leg exit also clears the same exact floor (as above).
    function test_premise_the_two_leg_route_also_clears_the_exact_floor() public {
        assertGe(_cexTwoLegs(), CEX_TRUE_CEIL, unicode"two legs ≥ ⌈B·ln(M/(M−H))⌉");
    }

    /// Path independence (WP Ch.1, "1.2 Early Exit and Penalty Pricing") holds on this harshest parameter set
    /// (`B` almost four times `W`, `n = 2`).
    function test_holds_two_way_splitting_is_not_cheaper() public {
        uint256 one = _cexOneShot();
        uint256 two = _cexTwoLegs();
        assertTrue(two >= one, "path independence: the two-leg total penalty must not be below the one-shot penalty");
    }

    /// Magnitude: two legs cost exactly 1 wei more.
    function test_two_way_costs_exactly_one_wei_more() public {
        uint256 one = _cexOneShot();
        uint256 two = _cexTwoLegs();
        assertEq(two - one, CEX_SPLIT_EXTRA, "two legs cost exactly 1 wei more than one shot");
    }

    /// The one-shot penalty on the counterexample fixture == the offline ratio → penalty value (pins the rounding
    /// direction again on a second fixture).
    /// Warning: the constant depends on the lnWad implementation; see the note on `CEX_ONE_EXP`.
    function test_counterexample_one_shot_penalty_equals_the_spec_value() public {
        assertEq(
            _cexOneShot(),
            CEX_ONE_EXP,
            unicode"counterexample fixture: one-shot penalty = ⌈B·(lnWad(⌈M·WAD/(M−h)⌉)+EPS_LN)/WAD⌉"
        );
    }

    /// The two-leg total penalty on the counterexample fixture == the sum of the two legs computed one by one.
    function test_counterexample_two_leg_total_equals_the_spec_value() public {
        assertEq(_cexTwoLegs(), CEX_TWO_EXP, "counterexample fixture: two-leg total penalty = sum of the two legs");
    }
}
