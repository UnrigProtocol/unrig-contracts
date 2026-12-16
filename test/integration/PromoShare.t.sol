// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {PayIn, PayOut, ClaimItem, ItemKind, Status, SettleRecord} from "../../src/interfaces/UnrigTypes.sol";

/// Promoter denominator conservation, and rounding dust stays in the pool.
///
/// Definitions (WP Ch.7):
///   denominator `promoDen = Σ_i (W_i·T_i(end) − D_i) + efroz` (includes the frozen weight of exited positions)
///   numerator   `promoNum = Σ_i (Wp_i·T_i(end) − Dp_i) + efrozP` (same basis)
///
/// The failure mode is a numerator that includes the frozen amount while the denominator does not: the promoters'
/// ratios then sum to more than 1, the promoter fee pool is overpaid as it is paid out pro rata, and the last
/// claimer gets nothing (the pool check stops them, permanently).
/// So this file must set up "someone exits midway (producing `efroz` / `efrozP`) + two promoters", with inputs
/// that do not divide evenly: with exact division the rounding direction cannot be detected at all.
///
/// Rounding: promoters use `fullMulDiv` (down), the creator's reduction uses `fullMulDivUp` (up).
/// Both round toward leaving funds in the pool; the dust is paid to neither side.
contract PromoShareTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant DAVE = address(0xDA7E);
    address constant P1 = address(0x9201);
    address constant P2 = address(0x9202);

    uint256 constant T0 = 1_700_000_000;

    uint40 START;
    uint40 END;
    uint256 mid;
    uint256 midPlain; // control market with no promoter
    uint32 pid1;
    uint32 pid2;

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

        vm.prank(P1);
        admin.registerPromoter();
        vm.prank(P2);
        admin.registerPromoter();
        pid1 = admin.promoterId(P1);
        pid2 = admin.promoterId(P2);

        START = uint40(T0);
        END = uint40(T0 + 60 days);
        mid = createMarket(CREATOR, 0, START, END, 3);
        // The control market must also be created here: once time is past `startTime`, creation reverts with
        // `StartInPast`
        midPlain = createMarket(CREATOR, 0, START, END, 3);
        vm.prank(DAVE);
        markets.buyIn(midPlain, 0, 1_000e18, address(0), PayIn.STABLE);
        // Both sides need money: with only one side bought, winning principal == total fund pool, so
        // distributable profit = gross − wPrincipal = 0 ⟹ protocol fee 0 ⟹ creator fee also 0, and that test
        // would be vacuous
        vm.prank(BOB);
        markets.buyIn(midPlain, 1, 2_000e18, address(0), PayIn.STABLE);

        // Amounts and timestamps deliberately chosen not to divide evenly
        vm.warp(T0 + 1 hours + 7);
        vm.prank(BOB);
        markets.buyIn(mid, 0, 1_333e18 + 7, P1, PayIn.STABLE);
        vm.warp(T0 + 3 days + 4211);
        vm.prank(CAROL);
        markets.buyIn(mid, 0, 2_777e18 + 13, P2, PayIn.STABLE);
        vm.warp(T0 + 9 days + 999);
        vm.prank(DAVE);
        markets.buyIn(mid, 1, 4_111e18 + 3, address(0), PayIn.STABLE);

        // Exit midway: produces efroz / efrozP
        vm.warp(T0 + 15 days + 12345);
        vm.prank(BOB);
        markets.exit(mid, 0, pid1, 400e18 + 1, 0, PayOut(false, false));
    }

    function _resolve(uint8 winner) internal {
        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        outcome.report(mid, winner, PayIn.STABLE);
        vm.warp(uint256(END) + 14 hours);
        assertEq(uint256(_st()), uint256(uint8(Status.LOCKED)), "precondition: locked");
        // Finalize the two used options; only then do the promoter and creator gates open
        markets.finalizeOption(mid, 0);
        markets.finalizeOption(mid, 1);
        assertTrue(markets.marketView(mid).finalizedReady, "precondition: finalized");
    }

    function _st() internal view returns (uint8 s) {
        (s,,,) = outcome.resolution(mid);
    }

    /// `Settlement._wellFormed`: only REFERRAL may carry `a` (option index), only POSITION may carry `b`
    /// (promoter ID); POSITION claims the key on the winning option, which is set by `r.w`.
    function _claim(address who, uint8 kind, uint256 a, uint256 b) internal returns (uint256 got) {
        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(kind, mid, a, b);
        uint256 b0 = stable.balanceOf(who);
        vm.prank(who);
        settlement.claim(items, PayOut(false, false));
        return stable.balanceOf(who) - b0;
    }

    /// Triggers lazy settlement with a claim that really pays (BOB's key on winning option 0, under P1).
    /// Triggering it with an unclaimable item would revert because nothing in the batch is claimable, and the
    /// settlement would revert with it.
    function _settleNow() internal {
        _claim(BOB, uint8(ItemKind.POSITION), 0, pid1);
    }

    // ===== Denominator basis =====

    /// The denominator includes `efroz` and the numerator `efrozP`, and both are non-zero here; otherwise there
    /// would be no way to tell whether the frozen amounts are included.
    function test_denominator_includes_frozen_weight() public {
        _resolve(0);
        uint256 efroz = markets.marketView(mid).efroz;
        uint256 efrozP = markets.marketView(mid).efrozP;
        assertTrue(efroz > 0, "precondition: someone really exited midway (efroz non-zero)");
        assertTrue(efrozP > 0, "precondition: the exit carried a referral ID (efrozP non-zero)");

        uint256 den = markets.weightView(mid).promoDen;
        uint256 num = markets.weightView(mid).promoNum;
        assertTrue(den > 0, "den");
        assertLe(num, den, "numerator does not exceed denominator");

        // The denominator really includes the frozen amount:
        // denominator == sum of the two options' finalized weights + efroz
        uint256 sumFin = markets.optionView(mid, 0).profitWeightTotal + markets.optionView(mid, 1).profitWeightTotal;
        assertEq(den, sumFin + efroz, unicode"promoDen == Σ finalized weight per option + efroz");

        uint256 sumFinP = markets.optionView(mid, 0).promoWeightTotal + markets.optionView(mid, 1).promoWeightTotal;
        assertEq(num, sumFinP + efrozP, unicode"promoNum == Σ promoted weight per option + efrozP");

        // Both views return the same values
        assertEq(markets.marketView(mid).promoDen, den, "promoDen: marketView and weightView agree");
        assertEq(markets.marketView(mid).promoNum, num, "promoNum: marketView and weightView agree");
    }

    /// Σ of promoter ratios ≤ 1: the two promoters' weights sum to at most the numerator, and the numerator is at
    /// most the denominator
    function test_promoter_weights_sum_within_the_numerator() public {
        _resolve(0);
        uint256 w1 = markets.promoterOption(mid, P1, 0).weight;
        uint256 w2 = markets.promoterOption(mid, P2, 0).weight;
        assertTrue(w1 > 0 && w2 > 0, "precondition: both promoters have weight");
        uint256 num = markets.weightView(mid).promoNum;
        assertLe(w1 + w2, num, unicode"sum of promoter weights ≤ numerator");
        assertLe(num, markets.weightView(mid).promoDen, unicode"numerator ≤ denominator");
    }

    // ===== Dust stays in the pool =====

    /// Both promoters can claim, and together they get at most the promoter fee pool `Hf`; the creator's
    /// deduction is ≥ what the two actually received (promoters round down, the creator's reduction rounds up,
    /// dust stays in the pool).
    ///
    /// An implementation whose denominator leaves out `efroz` pays the two more than `Hf` in total; the second
    /// claimer is then stopped by the pool check, permanently.
    function test_promoter_fees_fit_in_the_pool_and_dust_stays() public {
        _resolve(0);
        (SettleRecord memory r,,) = settlement.record(mid);
        // Trigger lazy settlement first so the record is populated
        if (r.mode == 0) {
            _settleNow();
            (r,,) = settlement.record(mid);
        }
        assertTrue(r.Hf > 0, "precondition: promoter fee pool non-zero");
        assertTrue(r.cF > 0, "precondition: creator's share non-zero");

        uint256 g1 = _claim(P1, uint8(ItemKind.REFERRAL), 0, 0);
        uint256 g2 = _claim(P2, uint8(ItemKind.REFERRAL), 0, 0);
        assertTrue(g1 > 0 && g2 > 0, "both promoters claimed");
        assertLe(g1 + g2, r.Hf, "sum of the two does not exceed the promoter fee pool");

        uint256 gc = _claim(CREATOR, uint8(ItemKind.CREATOR_FEE), 0, 0);
        uint256 deducted = r.cF - gc;
        assertLe(g1 + g2, deducted, unicode"creator's deduction ≥ what the two received (dust stays in the pool)");
        assertLe(gc, r.cF, "creator gets no more than their own share");
    }

    /// Claim order does not matter: in a different order everyone gets the same amount to the wei
    function test_claim_order_does_not_change_amounts() public {
        _resolve(0);
        uint256 snap = vm.snapshotState();

        _settleNow(); // trigger settlement first
        uint256 a1 = _claim(P1, uint8(ItemKind.REFERRAL), 0, 0);
        uint256 a2 = _claim(P2, uint8(ItemKind.REFERRAL), 0, 0);
        uint256 ac = _claim(CREATOR, uint8(ItemKind.CREATOR_FEE), 0, 0);

        vm.revertToState(snap);

        _settleNow();
        uint256 bc = _claim(CREATOR, uint8(ItemKind.CREATOR_FEE), 0, 0);
        uint256 b2 = _claim(P2, uint8(ItemKind.REFERRAL), 0, 0);
        uint256 b1 = _claim(P1, uint8(ItemKind.REFERRAL), 0, 0);

        assertEq(b1, a1, "P1 identical to the wei");
        assertEq(b2, a2, "P2 identical to the wei");
        assertEq(bc, ac, "creator identical to the wei");
        assertTrue(a1 != a2, "the two promoters get different amounts (this test is not 0 == 0)");
    }

    /// The inputs really do not divide evenly; otherwise the rounding direction cannot be detected
    function test_inputs_are_not_evenly_divisible() public {
        _resolve(0);
        uint256 den = markets.weightView(mid).promoDen;
        uint256 num = markets.weightView(mid).promoNum;
        (SettleRecord memory r,,) = settlement.record(mid);
        if (r.mode == 0) {
            _settleNow();
            (r,,) = settlement.record(mid);
        }
        assertTrue(den > 0 && num > 0 && r.Hf > 0, "all three values non-zero");
        // `Hf × num` is not a multiple of `den` ⟹ rounding up and rounding down give different results
        assertTrue(
            mulmod(r.Hf, num, den) != 0, unicode"Hf × promoNum not divisible by promoDen: rounding up and down differ"
        );
    }

    /// Market with no promoter: the creator takes the full share, not a single wei deducted
    /// (WP Ch.3; WP Ch.6, "Distribution")
    function test_creator_takes_full_share_when_no_promoter() public {
        uint256 plain = midPlain;
        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        outcome.report(plain, 0, PayIn.STABLE);
        vm.warp(uint256(END) + 14 hours);

        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(uint8(ItemKind.CREATOR_FEE), plain, 0, 0);
        uint256 b0 = stable.balanceOf(CREATOR);
        vm.prank(CREATOR);
        settlement.claim(items, PayOut(false, false));
        uint256 got = stable.balanceOf(CREATOR) - b0;

        (SettleRecord memory r,,) = settlement.record(plain);
        assertEq(got, r.cF, "no promoter: takes the full cF");
        assertTrue(r.cF > 0, "(precondition: cF non-zero)");
    }
}
