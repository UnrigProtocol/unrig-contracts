// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {LensLive} from "../base/LensLive.sol";
import {Vm} from "../base/Vm.sol";
import {
    PayIn,
    PayOut,
    ClaimItem,
    ItemResult,
    Receipt,
    ItemKind,
    ItemStatus,
    Status,
    Role
} from "../../src/interfaces/UnrigTypes.sol";
import {PositionInfo, PromoterOptionInfo, WeightInfo} from "../../src/interfaces/LensTypes.sol";

/// Self-promotion.
/// Rule: if the promoter named at buy-in is the buyer, the buy counts as having no promoter (pid = 0); it goes
/// through and does not revert. The whitepaper does not state this; it is by design, see known issues.
/// A creator may promote their own market and is counted as a normal promoter, with the normal split.
/// Real deployment (the 13 contracts of `Live` plus the three Lenses). Every claim runs `previewClaim` first, then
/// `claim`, and compares them field for field.
///
/// Fixture: each side buys 1000, the creator reports option 0 ⟹ profit 1000, protocol fee 15% = 150:
/// cF = 60, Hf = 15 (promoter 10%); minted = reserved 20000 − winning bucket 10000 = 10000: uC = 1000,
/// Hu = 250 (promoter 2.5%).
/// A promoter takes 10% of the protocol fee and 2.5% of minting; with a promoter the creator's share drops to
/// 30% and 7.5% (WP Ch.7).
///
/// An implementation that drops the buyer check fails `test_buyer_promoting_themselves_counts_as_no_promoter`
/// and `test_hasPromo_buyer_self_promotion_creator_claims_before_finalize`; one that also treats the creator as
/// no promoter fails `test_creator_promoting_own_market_is_a_real_promoter`,
/// `test_mixed_market_self_promotions_count_like_no_promoter` and
/// `test_hasPromo_creator_as_promoter_creator_waits_for_finalize`.
contract SelfPromotionTest is TestBase, LensLive {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant DAVE = address(0xDA7E);
    address constant PROMO = address(0x9909);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant X = 1_000e18;
    bytes32 constant PAID = keccak256("Paid(uint256,address,uint8,address,uint256)");
    bytes32 constant BOUGHT_IN = keccak256("BoughtIn(uint256,address,uint8,address,uint256,uint256,uint256,uint256)");

    uint40 START;
    uint40 END;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLensOnLive();
        fund(CREATOR);
        fund(BOB);
        fund(CAROL);
        fund(DAVE);
        START = uint40(T0);
        END = uint40(T0 + 30 days);
    }

    // ----- Helpers -----

    function _register(address who) internal returns (uint32 pid) {
        vm.prank(who);
        admin.registerPromoter();
        pid = admin.promoterId(who);
        assertTrue(pid != 0, "precondition: registered as a promoter");
    }

    /// Buys, and returns the promoter recorded in the BoughtIn event
    function _buy(address who, uint256 mid, uint8 option, address promoter) internal returns (address logged) {
        vm.recordLogs();
        vm.prank(who);
        markets.buyIn(mid, option, X, promoter, PayIn.STABLE);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 hits;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics.length == 4 && logs[i].topics[0] == BOUGHT_IN) {
                (logged,,,,) = abi.decode(logs[i].data, (address, uint256, uint256, uint256, uint256));
                ++hits;
            }
        }
        assertEq(hits, 1, "precondition: exactly one BoughtIn");
    }

    function _lock(uint256 mid) internal {
        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        outcome.report(mid, 0, PayIn.STABLE);
        vm.warp(uint256(END) + 14 hours);
        (uint8 st,,,) = outcome.resolution(mid);
        assertEq(uint256(st), uint256(uint8(Status.LOCKED)), "precondition: locked");
    }

    function _finalizeAll(uint256 mid, uint8 n) internal {
        for (uint8 i = 0; i < n; ++i) {
            markets.finalizeOption(mid, i);
        }
    }

    function _one(ItemKind k, uint256 mid, uint256 a) internal pure returns (ClaimItem[] memory items) {
        items = new ClaimItem[](1);
        items[0] = ClaimItem(uint8(k), mid, a, 0);
    }

    function _out() internal pure returns (PayOut memory) {
        return PayOut(false, false);
    }

    /// Preview first, then claim; compares the seven receipt fields and the four fields of each item one by one
    function _claimChecked(address user, ClaimItem[] memory items) internal returns (Receipt memory rc) {
        (ItemResult[] memory pr, Receipt memory prc,) = settlement.previewClaim(user, items, _out());
        vm.prank(user);
        ItemResult[] memory res;
        (res, rc) = settlement.claim(items, _out());
        assertEq(prc.stableTotal, rc.stableTotal, "stableTotal");
        assertEq(prc.usdcOut, rc.usdcOut, "usdcOut");
        assertEq(prc.stableDust, rc.stableDust, "stableDust");
        assertEq(prc.ethTotal, rc.ethTotal, "ethTotal");
        assertTrue(prc.asEth == rc.asEth, "asEth");
        assertEq(prc.unrigTotal, rc.unrigTotal, "unrigTotal");
        assertEq(prc.earlyTotal, rc.earlyTotal, "earlyTotal");
        for (uint256 i = 0; i < items.length; ++i) {
            assertEq(uint256(pr[i].status), uint256(res[i].status), "status");
            assertEq(pr[i].stableAmt, res[i].stableAmt, "stableAmt");
            assertEq(pr[i].ethAmt, res[i].ethAmt, "ethAmt");
            assertEq(pr[i].unrigAmt, res[i].unrigAmt, "unrigAmt");
        }
    }

    function _previewStatus(address user, ClaimItem[] memory items) internal view returns (uint256) {
        (ItemResult[] memory pr,,) = settlement.previewClaim(user, items, _out());
        return pr[0].status;
    }

    /// The promoter has no records in this market: both the Markets and the Lens promoter views read 0
    function _noPromoRecords(uint256 mid, address promoter, uint8 n) internal view {
        for (uint8 i = 0; i < n; ++i) {
            PromoterOptionInfo memory v = markets.promoterOption(mid, promoter, i);
            assertEq(v.Wr, 0, "Markets.promoterOption: Wr = 0");
            assertEq(v.weight, 0, "Markets.promoterOption: weight = 0");
        }
        (PromoterOptionInfo[] memory items,) = lensMkt.promoterOptionsPage(mid, promoter, 0, n);
        for (uint256 i = 0; i < items.length; ++i) {
            assertEq(items[i].Wr, 0, "Lens.promoterOptionsPage: Wr = 0");
            assertEq(items[i].weight, 0, "Lens.promoterOptionsPage: weight = 0");
        }
        WeightInfo memory w = markets.weightView(mid);
        assertEq(w.promoNum, 0, "market-wide promoter numerator promoNum = 0");
    }

    // ===== 1. The buyer names themselves =====

    function test_buyer_promoting_themselves_counts_as_no_promoter() public {
        uint32 pidBob = _register(BOB);
        uint256 mid = createMarket(CREATOR, 0, START, END, 3);
        vm.warp(T0 + 1 hours);
        assertEq(_buy(BOB, mid, 0, BOB), address(0), "the BoughtIn event logs the zero address as promoter");
        assertEq(_buy(CAROL, mid, 1, address(0)), address(0), "precondition: CAROL named no promoter");
        // The position is on the pid = 0 key, not on the pidBob key
        assertEq(markets.positionView(mid, BOB, 0, 0).P, X, "position on the pid = 0 key");
        assertEq(markets.positionView(mid, BOB, 0, pidBob).P, 0, "no position on the pid = BOB key");
        _noPromoRecords(mid, BOB, 3);
        _lock(mid);
        // The market is not flagged as having a promoter: the creator gets the full share without waiting for finalize
        Receipt memory rc = _claimChecked(CREATOR, _one(ItemKind.CREATOR_FEE, mid, 0));
        assertEq(rc.stableTotal, 60e18, unicode"the creator gets the full cF = 150 × 40% = 60 before finalize");
        assertEq(rc.unrigTotal, 1_000e18, unicode"the full uC = 10000 × 10% = 1000");
        _finalizeAll(mid, 2);
        assertEq(
            _previewStatus(BOB, _one(ItemKind.REFERRAL, mid, 0)),
            uint256(uint8(ItemStatus.NOTHING_OWED)),
            "nothing owed on BOB's referral item"
        );
    }

    // ===== 2. The creator promotes their own market (counted as a normal promoter) =====

    function test_creator_promoting_own_market_is_a_real_promoter() public {
        uint32 pidC = _register(CREATOR);
        uint256 mid = createMarket(CREATOR, 0, START, END, 3);
        vm.warp(T0 + 1 hours);
        assertEq(_buy(BOB, mid, 0, CREATOR), CREATOR, "the BoughtIn event logs the creator as promoter");
        assertEq(_buy(CAROL, mid, 1, CREATOR), CREATOR, "the BoughtIn event logs the creator as promoter");
        assertEq(markets.positionView(mid, BOB, 0, pidC).P, X, "position on the pid = creator key");
        assertEq(markets.positionView(mid, BOB, 0, 0).P, 0, "nothing on the pid = 0 key");
        assertEq(markets.promoterOption(mid, CREATOR, 0).Wr, X, "the creator's option-0 promoter record Wr = 1000");
        _lock(mid);
        // With a promoter, the creator's share waits for finalize
        assertEq(
            _previewStatus(CREATOR, _one(ItemKind.CREATOR_FEE, mid, 0)),
            uint256(uint8(ItemStatus.NOT_READY)),
            "promoter present (the creator): the creator's share is NOT_READY before finalize"
        );
        _finalizeAll(mid, 2);
        Receipt memory rc = _claimChecked(CREATOR, _one(ItemKind.CREATOR_FEE, mid, 0));
        assertEq(rc.stableTotal, 45e18, unicode"creator's share = 60 − 15 = 45 (30% of the protocol fee)");
        assertEq(rc.unrigTotal, 750e18, unicode"creator's share = 1000 − 250 = 750 (7.5% of minting)");
        rc = _claimChecked(CREATOR, _one(ItemKind.REFERRAL, mid, 0));
        assertEq(rc.stableTotal, 7.5e18, unicode"referral, option 0 = ⌊15 / 2⌋ = 7.5");
        assertEq(rc.unrigTotal, 125e18, unicode"referral, option 0 = ⌊250 / 2⌋ = 125");
        rc = _claimChecked(CREATOR, _one(ItemKind.REFERRAL, mid, 1));
        assertEq(rc.stableTotal, 7.5e18, "referral, option 1 = 7.5; both roles together 60 = cF without a promoter");
        assertEq(rc.unrigTotal, 125e18, "referral, option 1 = 125; together 1000 = uC without a promoter");
    }

    // ===== 3. A normal promoter: 10% of the protocol fee, 2.5% of minting =====

    function test_real_promoter_takes_10_and_2_5_percent() public {
        _register(PROMO);
        uint256 mid = createMarket(CREATOR, 0, START, END, 3);
        vm.warp(T0 + 1 hours);
        assertEq(_buy(BOB, mid, 0, PROMO), PROMO, "the BoughtIn event logs PROMO as promoter");
        assertEq(_buy(CAROL, mid, 1, PROMO), PROMO, "the BoughtIn event logs PROMO as promoter");
        _lock(mid);
        // A real promoter: the creator waits for finalize
        assertEq(
            _previewStatus(CREATOR, _one(ItemKind.CREATOR_FEE, mid, 0)),
            uint256(uint8(ItemStatus.NOT_READY)),
            "real promoter present: the creator's share is NOT_READY before finalize"
        );
        _finalizeAll(mid, 2);
        Receipt memory rc = _claimChecked(PROMO, _one(ItemKind.REFERRAL, mid, 0));
        assertEq(rc.stableTotal, 7.5e18, unicode"promoter, option 0: ⌊15 / 2⌋ = 7.5");
        assertEq(rc.unrigTotal, 125e18, unicode"promoter, option 0: ⌊250 / 2⌋ = 125");
        rc = _claimChecked(PROMO, _one(ItemKind.REFERRAL, mid, 1));
        assertEq(rc.stableTotal, 7.5e18, "promoter, option 1: 7.5");
        assertEq(rc.unrigTotal, 125e18, "promoter, option 1: 125");
        rc = _claimChecked(CREATOR, _one(ItemKind.CREATOR_FEE, mid, 0));
        assertEq(rc.stableTotal, 45e18, unicode"creator 60 − 15 = 45 (30% of the protocol fee)");
        assertEq(rc.unrigTotal, 750e18, unicode"creator 1000 − 250 = 750 (7.5% of minting)");
    }

    // ===== 4. All three cases in one market =====

    /// M: BOB names PROMO (a real promoter), CAROL names herself (CAROL is registered, so the buyer check applies),
    /// DAVE names CREATOR (a real promoter).
    /// K (control): the same three buys at the same moment; BOB names PROMO, DAVE names CREATOR, and only CAROL
    /// names no promoter.
    /// Required: a buyer's self-promoted buy is exactly like naming no promoter. It enters no promoter's numerator
    /// and stays in the market-wide weight denominator as usual.
    /// So M and K must match item by item in promoter numerator, denominator and every party's claim; the amounts
    /// are also checked against the whitepaper formula computed in the test.
    function test_mixed_market_self_promotions_count_like_no_promoter() public {
        _register(PROMO);
        _register(CAROL);
        _register(CREATOR);
        uint256 m = createMarket(CREATOR, 0, START, END, 3);
        uint256 k = createMarket(CREATOR, 0, START, END, 3);
        vm.warp(T0 + 1 hours);
        assertEq(_buy(BOB, m, 0, PROMO), PROMO, "M: BOB -> PROMO");
        assertEq(_buy(CAROL, m, 1, CAROL), address(0), unicode"M: CAROL names herself ⟹ zero address");
        assertEq(_buy(DAVE, m, 2, CREATOR), CREATOR, unicode"M: DAVE names the creator ⟹ creator logged");
        _buy(BOB, k, 0, PROMO);
        _buy(CAROL, k, 1, address(0));
        _buy(DAVE, k, 2, CREATOR);

        // Both markets report option 0 at the same moment and lock at the same moment
        vm.warp(uint256(END) + 1 hours);
        vm.startPrank(CREATOR);
        outcome.report(m, 0, PayIn.STABLE);
        outcome.report(k, 0, PayIn.STABLE);
        vm.stopPrank();
        vm.warp(uint256(END) + 14 hours);
        assertEq(
            _previewStatus(CREATOR, _one(ItemKind.CREATOR_FEE, m, 0)),
            uint256(uint8(ItemStatus.NOT_READY)),
            "real promoter present: hasPromo is still true, waits for finalize"
        );
        _finalizeAll(m, 3);
        _finalizeAll(k, 3);

        // Weights change over time; read them after finalize (T frozen at endTime)
        WeightInfo memory wm = markets.weightView(m);
        WeightInfo memory wk = markets.weightView(k);
        uint256 wP = markets.promoterOption(m, PROMO, 0).weight;
        uint256 wC = markets.promoterOption(m, CREATOR, 2).weight;
        assertTrue(wP > 0, "precondition: PROMO has promoter weight on option 0");
        assertTrue(wC > 0, "the creator has promoter weight on option 2");
        assertEq(wm.promoNum, wP + wC, "numerator = PROMO's buy + the creator's buy; CAROL's is not in it");
        assertTrue(wm.promoDen > wm.promoNum, "denominator larger than numerator: CAROL's buy is in the denominator");
        assertEq(wm.promoNum, wk.promoNum, "numerator same as the control market");
        assertEq(wm.promoDen, wk.promoDen, "denominator same as control: self-promoted funds stay in it");
        assertEq(markets.promoterOption(m, CAROL, 1).weight, 0, "no promoter weight under CAROL");
        _mixedPromoAndCreator(m, k, wP, wm.promoNum, wm.promoDen);
        assertEq(
            _previewStatus(CAROL, _one(ItemKind.REFERRAL, m, 1)),
            uint256(uint8(ItemStatus.NOTHING_OWED)),
            "nothing owed to CAROL as a promoter"
        );
        _mixedCreatorReferral(m, k, wC, wm.promoDen);
    }

    /// Claims for test 4: PROMO and the creator, matching the control market item by item
    function _mixedPromoAndCreator(uint256 m, uint256 k, uint256 wP, uint256 num, uint256 den) internal {
        // profit = 3000 − 1000 = 2000, protocol fee 300: cF = 120, Hf = 300 × 10% = 30
        uint256 pFee = (30e18 * wP) / den; // promoter side: by that option's promoter weight, rounded down
        uint256 rf = (30e18 * num + den - 1) / den; // creator side: by the market-wide numerator, rounded up
        Receipt memory rp = _claimChecked(PROMO, _one(ItemKind.REFERRAL, m, 0));
        assertEq(rp.stableTotal, pFee, unicode"PROMO = ⌊Hf × option promoter weight ÷ market-wide weight⌋");
        Receipt memory rc = _claimChecked(CREATOR, _one(ItemKind.CREATOR_FEE, m, 0));
        assertEq(rc.stableTotal, 120e18 - rf, unicode"creator = cF − ⌈Hf × promoNum ÷ promoDen⌉");
        // Item by item, same as the control market
        Receipt memory rpk = _claimChecked(PROMO, _one(ItemKind.REFERRAL, k, 0));
        Receipt memory rck = _claimChecked(CREATOR, _one(ItemKind.CREATOR_FEE, k, 0));
        assertEq(rp.stableTotal, rpk.stableTotal, "PROMO protocol-fee share same as the control market");
        assertEq(rp.unrigTotal, rpk.unrigTotal, "PROMO minting share same as the control market");
        assertEq(rc.stableTotal, rck.stableTotal, "creator protocol-fee share same as the control market");
        assertEq(rc.unrigTotal, rck.unrigTotal, "creator minting share same as the control market");
    }

    /// Claims for test 4: the creator, as promoter, claims option 2; same as the control market
    function _mixedCreatorReferral(uint256 m, uint256 k, uint256 wC, uint256 den) internal {
        Receipt memory rr = _claimChecked(CREATOR, _one(ItemKind.REFERRAL, m, 2));
        assertEq(rr.stableTotal, (30e18 * wC) / den, unicode"creator's referral 2 = ⌊Hf × wC ÷ promoDen⌋");
        Receipt memory rrk = _claimChecked(CREATOR, _one(ItemKind.REFERRAL, k, 2));
        assertEq(rr.stableTotal, rrk.stableTotal, "creator's referral share same as the control market");
        assertEq(rr.unrigTotal, rrk.unrigTotal, "creator's referral minting share same as the control market");
    }

    // ===== 5. Zero winners with a promoter (each party's share of the total fund pool) =====

    /// Both buys name PROMO (promoter weight ratio = 1); the creator reports option 2, which nobody bought ⟹ zero
    /// winners, and the protocol fee is taken on the whole pool:
    /// total 2000 × 15% = 300: staking pool 120 (6%), Protocol Treasury fee share 60 + remainder 1700 = 1760 (88%);
    /// Hf = 300 × 10% = 30: promoter ⌊30/2⌋ = 15 on each option, 30 in total (1.5%); creator 120 − 30 = 90 (4.5%).
    function test_zero_winner_with_promoter_shares_of_the_gross_pool() public {
        _register(PROMO);
        uint256 mid = createMarket(CREATOR, 0, START, END, 3);
        vm.warp(T0 + 1 hours);
        _buy(BOB, mid, 0, PROMO);
        _buy(CAROL, mid, 1, PROMO);
        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        outcome.report(mid, 2, PayIn.STABLE);
        vm.warp(uint256(END) + 14 hours);
        _finalizeAll(mid, 2);
        // Settlement-time payouts, split by the role in the Paid event (excluding the bond pool and the creation fee
        // paid at market creation)
        vm.recordLogs();
        settlement.settle(mid);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 stake;
        uint256 treasury;
        uint256 zwRest;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics.length < 2 || logs[i].topics[0] != PAID || uint256(logs[i].topics[1]) != mid) continue;
            (uint8 role,, uint256 amount) = abi.decode(logs[i].data, (uint8, address, uint256));
            if (role == uint8(Role.STAKING)) stake += amount;
            else if (role == uint8(Role.TREASURY)) treasury += amount;
            else if (role == uint8(Role.ZERO_WINNER_REST)) zwRest += amount;
        }
        assertEq(stake, 120e18, unicode"staking pool = 300 × 40% = 120 (6% of the total pool)");
        assertEq(treasury, 60e18, unicode"Protocol Treasury's protocol-fee share = 300 × 20% = 60");
        assertEq(
            zwRest,
            1_700e18,
            unicode"zero-winner rest 2000 − 300 = 1700 to the Protocol Treasury; total 1760 (88% of the pool)"
        );
        Receipt memory rp = _claimChecked(PROMO, _one(ItemKind.REFERRAL, mid, 0));
        assertEq(rp.stableTotal, 15e18, unicode"promoter, option 0 = ⌊30 / 2⌋ = 15");
        Receipt memory rp1 = _claimChecked(PROMO, _one(ItemKind.REFERRAL, mid, 1));
        assertEq(rp1.stableTotal, 15e18, "promoter, option 1 = 15; 30 in total (1.5% of the total pool)");
        Receipt memory rc = _claimChecked(CREATOR, _one(ItemKind.CREATOR_FEE, mid, 0));
        assertEq(rc.stableTotal, 90e18, unicode"creator = 120 − 30 = 90 (4.5% of the total pool)");
    }

    // ===== 6, 7. hasPromo only =====
    // Tests 1 and 2 check the event first, so a broken implementation fails there first. These two tests skip the
    // event and the bookkeeping and check only the effect of hasPromo:
    // 6: a market with only buyer self-promotion has no promoter, so the creator gets the full share before
    //    finalize; an implementation without the buyer check sets hasPromo to true and the claim reverts.
    // 7: a market where the creator is the promoter has a promoter, so the creator's share waits for finalize; an
    //    implementation that treats the creator as no promoter leaves hasPromo false and pays the full share at once.

    function test_hasPromo_buyer_self_promotion_creator_claims_before_finalize() public {
        _register(BOB);
        uint256 mid = createMarket(CREATOR, 0, START, END, 3);
        vm.warp(T0 + 1 hours);
        _buy(BOB, mid, 0, BOB);
        _buy(CAROL, mid, 1, address(0));
        _lock(mid);
        Receipt memory rc = _claimChecked(CREATOR, _one(ItemKind.CREATOR_FEE, mid, 0));
        assertEq(rc.stableTotal, 60e18, "not finalized: the creator gets the full cF = 60");
        assertEq(rc.unrigTotal, 1_000e18, "not finalized: the creator gets the full uC = 1000");
    }

    function test_hasPromo_creator_as_promoter_creator_waits_for_finalize() public {
        _register(CREATOR);
        uint256 mid = createMarket(CREATOR, 0, START, END, 3);
        vm.warp(T0 + 1 hours);
        _buy(BOB, mid, 0, CREATOR);
        _buy(CAROL, mid, 1, CREATOR);
        _lock(mid);
        assertEq(
            _previewStatus(CREATOR, _one(ItemKind.CREATOR_FEE, mid, 0)),
            uint256(uint8(ItemStatus.NOT_READY)),
            "not finalized: the creator's share is NOT_READY"
        );
        vm.prank(CREATOR);
        (bool ok,) =
            address(settlement).call(abi.encodeCall(settlement.claim, (_one(ItemKind.CREATOR_FEE, mid, 0), _out())));
        assertFalse(ok, "not finalized: claiming the creator's share reverts");
    }
}
