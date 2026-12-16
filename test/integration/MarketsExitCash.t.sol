// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {PayIn, PayOut} from "../../src/interfaces/UnrigTypes.sol";

/// Cash an exiter actually receives == h − penalty (closed form in WP Ch.1, "1.2 Early Exit and Penalty Pricing").
///
/// No expected value in this file comes from the implementation: `PEN_EXP` / `NET_EXP` are decimal constants
/// computed offline (derivation in the comment block below), and the tests measure the balance difference across
/// the exit, not the `quoteExit` quote. Same approach as `_zwExp()` in `Settlement.t.sol`.
///
/// ----- The defect this file pins down -----
/// The penalty is paid out to the exiter and also still recorded in `penaltyPool`: the same money counted twice.
/// `optionPoolPaid` then exceeds `totalPrincipal + penaltyPool`, the extra stays in the pool and is shared among the
/// winners, the pool comes up short at settlement, and the last claimants get nothing, 100% of the time.
/// Either of these changes produces exactly that:
///   (a) in `Markets.exit`:       `_exitPay(mid, r.net, out)` → `_exitPay(mid, r.net + r.penalty, out)`
///   (b) in `Markets._exitStep`:  `r.net = x.h - pen;`        → `r.net = x.h;`
/// With this fixture both make the exiter receive `100e18` instead of `13.695…e18`: 630% too much on a single exit.
///
/// ----- Why the fixture carries a 1207 wei remainder -----
/// If `B` were a whole multiple of WAD (e.g. `300e18`), then `b·ln % 1e18 == 0`: #8's round-up would always equal
/// the round-down on that fixture, and a defect such as rounding down with `mulDiv` would go unnoticed. Likewise, if the remainder
/// of `M·1e18 % (M − h)` is too small, turning #6's `⌈⌉` into `⌊⌋` changes `ratio` by only 1 wei, `lnWad` absorbs
/// it, and everything stays green.
/// So `BUY_CAROL` is `300e18 + 1207`, a point found by an offline scan that satisfies all three:
///   · `b·ln % 1e18 = 217_073_297_195_745_089 ≠ 0`  → #8's ⌈⌉ and ⌊⌋ differ by 1 wei;
///   · `ratio`'s ⌈⌉ and ⌊⌋ differ by 1 wei, and that 1 wei does carry into `lnWad` → #8's pen differs by 300 wei;
///   · the correct value still lies strictly inside the WP Ch.1 true-value band (touching neither end).
///
/// ----- One assertion per test -----
/// A defective build fails on the first assertion, so any later assertions packed into the same test never run.
/// Each numeric assertion below therefore has a test of its own; non-degeneracy preconditions are in separate
/// tests, and the precondition assertions themselves are not meant to catch the defect.
contract MarketsExitCashTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant WAD = 1e18;

    // ----- Fixture inputs (all chosen by this test, none read from the contracts) -----
    uint256 constant BUY_BOB = 100e18; // BOB buys option 0
    /// CAROL buys option 1. Deliberately carries a 1207 wei remainder so both rounding directions (#6 and #8) are
    /// really exercised.
    uint256 constant BUY_CAROL = 300_000_000_000_000_001_207;
    uint256 constant H = 100e18; // BOB exits his whole position

    /// The three pricing inputs at exit time, hard-coded from the fixture:
    /// `M = sum of the two principals`, `W = option 0's principal`,
    /// `B = M − W = principal on the other side` (WP Ch.1)
    uint256 constant M_EXP = 400_000_000_000_000_001_207;
    uint256 constant W_EXP = 100e18;
    uint256 constant B_EXP = 300_000_000_000_000_001_207;

    // ══════════════════════════════════════════════════════════════════════
    // Expected values: all computed offline, none taken from the implementation
    // ══════════════════════════════════════════════════════════════════════
    //
    // WP Ch.1, "1.2 Early Exit and Penalty Pricing", closed form:  net proceeds = h − B·ln( M / (M − h) )
    // Split into three fixed-point steps, each with its rounding direction fixed (#6 / #7 / #8):
    //   #6  ratio = ⌈ M·1e18 / (M − h) ⌉                (`mulDivUp`, round up)
    //   #7  ln    = lnWad(ratio) + EPS_LN               (EPS_LN = 2 wei)
    //   #8  pen   = ⌈ B·ln / 1e18 ⌉                     (`mulDivUp`, round up)
    //       net   = h − pen
    //
    // Plugging in this fixture (M = 400000000000000001207, B = 300000000000000001207, h = 100e18), computed offline
    // two ways (true ln with 80-digit `decimal`, and `lnWad`'s polynomial replicated step by step in Python integer
    // arithmetic); both give the same numbers on this fixture:
    //
    //   ratio = ⌈ 400000000000000001207·1e18 / 300000000000000001207 ⌉ = 1333333333333333332
    //   ln    = lnWad(ratio) + 2                                        =  287682072451780928
    //   pen   = ⌈ 300000000000000001207 · 287682072451780928 / 1e18 ⌉   = 86304621735534278748
    //   net   = 100e18 − pen                                            = 13695378264465721252
    //
    // None of these constants was obtained by calling `quoteExit` or any other contract function (that would make
    // the check same-source again). Whether they really are the whitepaper value is checked independently by
    // `test_constants_sit_inside_the_whitepaper_band` below: by the definition of EPS_LN, pen can only fall in the
    // 600 wei wide band from "true value, rounded up" to "true value + B·EPS_LN/1e18, rounded up" (EPS_LN = 2);
    // both endpoints are also computed offline at high precision.
    uint256 constant PEN_EXP = 86_304_621_735_534_278_748;
    uint256 constant NET_EXP = 13_695_378_264_465_721_252;

    /// #7's `ln` (`lnWad(ratio) + EPS_LN`). Used only in a precondition test to show that #8's ⌈⌉ is not a no-op;
    /// it is not the expected value of any assertion that catches the defect.
    uint256 constant LN_EXP = 287_682_072_451_780_928;

    /// WP Ch.1 true value B·ln(M/(M−h)) = 86304621735534278277.2479…, rounded up
    uint256 constant PEN_LO = 86_304_621_735_534_278_278;
    /// True value + B·EPS_LN/1e18 (EPS_LN = 2 ⟹ ≈ +600 wei), rounded up: the farthest point EPS_LN allows
    uint256 constant PEN_HI = 86_304_621_735_534_278_878;

    uint40 START;
    uint40 END;
    uint256 mid;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        fund(BOB);
        fund(CAROL);

        START = uint40(T0);
        END = uint40(T0 + 365 days);
        mid = createMarket(CREATOR, 0, START, END, 3);

        vm.prank(BOB);
        markets.buyIn(mid, 0, BUY_BOB, address(0), PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(mid, 1, BUY_CAROL, address(0), PayIn.STABLE);

        // Wait a few days before exiting so T / G have actually moved; otherwise the tests would only cover the
        // degenerate "buy and exit in the same block" path
        vm.warp(T0 + 5 days);
    }

    /// Exit and measure the cash actually received: BOB's settlement-asset balance difference across the exit.
    /// `PayOut(false, false)` = no conversion; Markets sends the stablecoin straight to the caller, so the balance
    /// difference is exactly what was received.
    function _exitAndMeasureCash() internal returns (uint256 received) {
        uint256 b0 = stable.balanceOf(BOB);
        vm.prank(BOB);
        markets.exit(mid, 0, 0, H, 0, PayOut(false, false));
        received = stable.balanceOf(BOB) - b0;
    }

    /// Exit and measure how far Markets' own settlement-asset balance dropped (how much money actually left)
    function _exitAndMeasureOutflow() internal returns (uint256 outflow) {
        uint256 b0 = stable.balanceOf(address(markets));
        vm.prank(BOB);
        markets.exit(mid, 0, 0, H, 0, PayOut(false, false));
        outflow = b0 - stable.balanceOf(address(markets));
    }

    // ══════════════ Preconditions: only show the fixture is not degenerate; they do not catch the defect ═════

    /// The three pricing inputs at exit time really are the three numbers the constants assume.
    /// If this test fails, the fixture itself has drifted (e.g. the creation fee got counted as principal) and the
    /// expected values of the four tests below are all void, so this one has to hold first.
    function test_premise_pricing_inputs_are_what_the_constants_assume() public view {
        assertEq(markets.marketView(mid).totalPrincipal, M_EXP, "precondition: M = 400000000000000001207");
        assertEq(markets.optionView(mid, 0).W, W_EXP, unicode"precondition: W₀ = 100e18");
        assertEq(M_EXP - W_EXP, B_EXP, unicode"precondition: B = M − W = 300000000000000001207 (WP Ch.1: other side)");
        assertEq(markets.marketView(mid).penaltyPool, 0, "precondition: penalty pool is empty before the exit");
    }

    /// The expected values are non-degenerate: the penalty is nonzero, the net proceeds are nonzero, and
    /// net proceeds ≠ h.
    /// The last one is what this whole file hinges on: with a fixture where `NET_EXP == H`, "pay net" and "pay h"
    /// give exactly the same number and the whole file tests nothing.
    function test_premise_expected_values_are_not_degenerate() public pure {
        assertTrue(PEN_EXP > 0, "precondition: penalty is nonzero");
        assertTrue(
            NET_EXP > 0, "precondition: net proceeds nonzero (otherwise `if (r.net != 0)` in `Markets.exit` never runs)"
        );
        assertTrue(NET_EXP != H, unicode"precondition: net proceeds ≠ h, so the two variants can be told apart");
        assertEq(NET_EXP + PEN_EXP, H, "precondition: the two constants agree, net + pen == h");
    }

    /// The expected constant really is the WP Ch.1 value, not copied back from the implementation.
    /// EPS_LN (#7) is defined as "the most lnWad can fall below the exact value", so `pen` can only lie in the band
    /// between `PEN_LO` ("true value, rounded up") and `PEN_HI` ("true value + B·EPS_LN/1e18, rounded up").
    /// Both endpoints come from an offline 80-digit decimal `ln`.
    /// `PEN_EXP` lies strictly inside the band, touching neither end.
    function test_constants_sit_inside_the_whitepaper_band() public pure {
        assertGe(PEN_EXP, PEN_LO, "penalty must not be below the WP Ch.1 true value rounded up");
        assertLe(PEN_EXP, PEN_HI, "penalty must not exceed the farthest point EPS_LN allows");
        assertTrue(
            PEN_EXP > PEN_LO && PEN_EXP < PEN_HI,
            "precondition: strictly inside the band, so a wrong endpoint would also show up"
        );
    }

    /// Precondition: both rounding directions (#6 and #8) are really exercised.
    /// With `B = 300e18` (a whole multiple of WAD), `b·ln % 1e18 == 0`, and changing #8's `mulDivUp` to `mulDiv`
    /// would not fail a single test.
    /// This test turns "the remainder is nonzero" into an assertion: if someone later makes `BUY_CAROL` a round
    /// number, it fails here first instead of that check quietly switching off. Both remainders are computed from
    /// the offline constants, not read from the contracts.
    function test_premise_both_rounding_ceilings_are_live() public pure {
        assertTrue((B_EXP * LN_EXP) % WAD != 0, unicode"precondition: #8's ⌈⌉ is live (b·ln not divisible by WAD)");
        assertTrue(
            (M_EXP * WAD) % (M_EXP - H) != 0, unicode"precondition: #6's ⌈⌉ is live (M·WAD not divisible by M−h)"
        );
        assertEq(PEN_EXP, (B_EXP * LN_EXP) / WAD + 1, unicode"precondition: PEN_EXP is the ⌈b·ln/WAD⌉ side");
    }

    // ══════════════ The four tests that catch the defect: one assertion each ══════════════

    /// ① Cash the exiter actually receives == h − penalty.
    ///
    /// This measures the balance difference, not the quote: `quoteExit` and `_exitStep` share the same code, so if
    /// both are wrong they still agree to the wei. Change (a) (paying `r.net + r.penalty`) and change (b)
    /// (`r.net = x.h`) both turn this number into `100e18`, while the expected value is the offline `NET_EXP`, so
    /// this assertion fails.
    function test_exiter_cash_received_equals_h_minus_penalty() public {
        assertEq(_exitAndMeasureCash(), NET_EXP, unicode"received = h − B·ln(M/(M−h)) (WP Ch.1)");
    }

    /// ② Only that much actually leaves the contract.
    /// Kept separate from ①: if ① were fooled by "an extra payment to someone else" (received is right, outflow is
    /// too large), this test still fails.
    function test_markets_pays_out_exactly_the_net() public {
        assertEq(_exitAndMeasureOutflow(), NET_EXP, "Markets settlement-asset outflow = net proceeds");
    }

    /// ③ The penalty pool grows by exactly the penalty (the penalty went into the pool and was not lost).
    function test_penalty_pool_grows_by_exactly_the_penalty() public {
        uint256 p0 = markets.marketView(mid).penaltyPool;
        vm.prank(BOB);
        markets.exit(mid, 0, 0, H, 0, PayOut(false, false));
        assertEq(markets.marketView(mid).penaltyPool - p0, PEN_EXP, "penalty pool increase = penalty");
    }

    /// ④ The same money must not be counted twice.
    /// This is the conservation law combining ① and ③: what the exiter takes plus what stays in the penalty pool
    /// adds up to exactly h. The expected value `H` is a fixture input, not taken from the implementation.
    /// If the penalty is both paid to the exiter and still recorded in the pool, this becomes
    /// `100e18 + 86.3e18 ≠ 100e18`; the extra 86.3e18 stays in the pool and is shared among the winners, so the pool
    /// comes up short at settlement and the last claimants get nothing.
    function test_cash_out_plus_pool_growth_never_exceeds_the_stake() public {
        uint256 p0 = markets.marketView(mid).penaltyPool;
        uint256 received = _exitAndMeasureCash();
        uint256 poolGrowth = markets.marketView(mid).penaltyPool - p0;
        assertEq(received + poolGrowth, H, "received + penalty pool increase == h (the same money is counted once)");
    }
}
