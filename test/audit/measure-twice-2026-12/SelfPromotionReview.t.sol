// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {SelfPromotionScenarios} from "./SelfPromotionScenarios.sol";
import {LensLive} from "../../base/LensLive.sol";
import {DeploySplit} from "../../base/DeploySplit.sol";
import {Lens} from "../../../src/Lens.sol";
import {IMarkets} from "../../../src/interfaces/IMarkets.sol";
import {ILensMarkets} from "../../../src/interfaces/ILens.sol";
import {IUnrigToken} from "../../../src/interfaces/IUnrigToken.sol";
import {FixedPointMathLib} from "../../../src/lib/FixedPointMathLib.sol";
import {
    ClaimItem,
    Receipt,
    ItemKind,
    ItemStatus,
    Mode,
    InputKind,
    QuoteCode,
    PayIn
} from "../../../src/interfaces/UnrigTypes.sol";
import {Entitlement, ReferralItem, MarketInfo} from "../../../src/interfaces/LensTypes.sol";

/// Regression tests for self-promotion and the promoter split. A buyer who names themselves as promoter counts as
/// no promoter; a creator named by someone else is a real promoter. A promoter takes 10% of the protocol fee and
/// 2.5% of minting, and the creator's 40% / 10% drops toward 30% / 7.5% in proportion to the promoter weight ratio.
/// The two concrete contracts at the end of the file run every case, on the single-contract layout and on the
/// production layout.
abstract contract SelfPromotionCases is SelfPromotionScenarios {
    uint256 internal constant PAID_ = uint256(uint8(ItemStatus.PAID));
    uint256 internal constant NOTHING_ = uint256(uint8(ItemStatus.NOTHING_OWED));
    uint256 internal constant NOT_READY_ = uint256(uint8(ItemStatus.NOT_READY));

    function _fl(uint256 a, uint256 b, uint256 c) internal pure returns (uint256) {
        return FixedPointMathLib.fullMulDiv(a, b, c);
    }

    function _ce(uint256 a, uint256 b, uint256 c) internal pure returns (uint256) {
        return FixedPointMathLib.fullMulDivUp(a, b, c);
    }

    // ===== 1. Self-promotion =====

    /// S1 Buyer names themselves: counts as no promoter (event, position key, referral record, hasPromo, and the
    /// creator claims the full share before finalize)
    function test_buyer_names_self_counts_as_no_promoter() public {
        uint32 pidB = _reg(aBOB);
        uint256 mid = _mkt(aCRE, 3);
        vm.warp(aT0 + 1 hours);
        assertEq(_buy(aBOB, mid, 0, aX, aBOB), address(0), "BoughtIn.promoter is zero");
        assertEq(_buy(aCAROL, mid, 1, aX, address(0)), address(0), "control: no promoter named");
        assertEq(_posView(mid, aBOB, 0, 0).P, aX, "position under pid=0");
        assertEq(_posView(mid, aBOB, 0, pidB).P, 0, "no position under pid=BOB");
        assertEq(_sl(_posSlot(mid, aBOB, 0, 0)) & type(uint128).max, aX, "raw slot: position under pid=0");
        assertEq(_sl(_posSlot(mid, aBOB, 0, pidB)), 0, "raw slot: pid=BOB key is empty");
        assertEq(_qExit(mid, aBOB, 0, 0, 1), uint256(uint8(QuoteCode.OK)), "exit quote OK under pid=0");
        assertEq(_qExit(mid, aBOB, 0, pidB, 1), uint256(uint8(QuoteCode.NO_POSITION)), "pid=BOB key: NO_POSITION");
        _assertNoPromoAnywhere(mid, 3);
        _assertNoPromoFor(mid, aBOB, 3);

        _report(mid, aCRE, 0);
        _toLocked(mid);
        // Not finalized: creator claims the full share (profit 1000, protocol fee 150, cF 60; minted 10000, uC 1000)
        Receipt memory rc = _claim1(aCRE, ItemKind.CREATOR_FEE, mid, 0, 0);
        assertEq(rc.stableTotal, 60e18, "creator gets the full 40% before finalize");
        assertEq(rc.unrigTotal, 1_000e18, "creator gets the full 10% of minting before finalize");
        _finalizeAll(mid, 3);
        _assertNoPromoAnywhere(mid, 3);
        _assertNoPromoFor(mid, aBOB, 3);
        for (uint256 i = 0; i < 3; ++i) {
            assertEq(_status(aBOB, ItemKind.REFERRAL, mid, i, 0), NOTHING_, "BOB's referral items: nothing owed");
        }
        _claimReverts(aBOB, _item(ItemKind.REFERRAL, mid, 0, 0), SEL_NOTHING, "BOB's referral claim reverts");
        rc = _claim1(aBOB, ItemKind.POSITION, mid, 0, 0);
        assertEq(rc.stableTotal, 1_850e18, "BOB: principal 1000 + profit 850");
        assertEq(rc.unrigTotal, 7_000e18, "BOB: 70% of minting");
        assertEq(_status(aBOB, ItemKind.POSITION, mid, 0, pidB), NOTHING_, "position item under pid=BOB: nothing owed");
    }

    /// S2 Naming the creator (another buyer, and the creator buying). When someone else buys, the creator is a real
    /// promoter; when the creator buys and names themselves, the promoter is the buyer and counts as no promoter
    function test_creator_named_as_promoter_is_real_unless_buyer() public {
        uint32 pidC = _reg(aCRE);
        uint256 mid = _mkt(aCRE, 3);
        vm.warp(aT0 + 1 hours);
        assertEq(_buy(aBOB, mid, 0, aX, aCRE), aCRE, "another buyer names the creator: creator recorded");
        assertEq(_buy(aCRE, mid, 1, aX, aCRE), address(0), "creator names self on own buy: recorded as zero");
        assertEq(_posView(mid, aBOB, 0, pidC).P, aX, "BOB's position under pid=creator");
        assertEq(_posView(mid, aBOB, 0, 0).P, 0, "nothing under pid=0");
        assertEq(_posView(mid, aCRE, 1, 0).P, aX, "creator's position under pid=0");
        assertTrue(_hasPromoRaw(mid), "promoter present: hasPromo set");

        _report(mid, aCRE, 0);
        _toLocked(mid);
        assertEq(
            _status(aCRE, ItemKind.CREATOR_FEE, mid, 0, 0), NOT_READY_, "promoter present: NOT_READY before finalize"
        );
        _finalizeAll(mid, 3);
        // Weights change over time; read them after finalize (T is frozen at endTime)
        uint256 wB = _w(mid, aBOB, 0, pidC);
        uint256 den = wB + _w(mid, aCRE, 1, 0);
        _assertWeights(mid, wB, den);
        Exp memory x = _expOption(2 * aX, aX, 10_000e18);
        Receipt memory rc = _claim1(aCRE, ItemKind.CREATOR_FEE, mid, 0, 0);
        assertEq(rc.stableTotal, x.cF - _ce(x.Hf, wB, den), unicode"creator's share = cF − ⌈Hf·wB/den⌉");
        assertEq(rc.unrigTotal, x.uC - _ce(x.Hu, wB, den), unicode"creator's minting = uC − ⌈Hu·wB/den⌉");
        Receipt memory rr = _claim1(aCRE, ItemKind.REFERRAL, mid, 0, 0);
        assertEq(rr.stableTotal, _fl(x.Hf, wB, den), unicode"creator's referral, option 0 = ⌊Hf·wB/den⌋");
        assertEq(rr.unrigTotal, _fl(x.Hu, wB, den), unicode"creator's referral minting = ⌊Hu·wB/den⌋");
        assertLe(x.cF - rc.stableTotal - rr.stableTotal, 1, "both identities together: at most 1 wei short of cF");
        assertEq(_status(aCRE, ItemKind.REFERRAL, mid, 1, 0), NOTHING_, "creator's own buy not in the referral record");
        assertEq(_status(aCRE, ItemKind.POSITION, mid, 0, 0), NOTHING_, "creator's position lost: nothing owed");
    }

    /// S3 Naming an unregistered address = no promoter; naming a registered promoter is recorded as usual (also a
    /// positive control for the raw-slot reads)
    function test_unregistered_is_none_and_real_promoter_is_recorded() public {
        uint32 pidP = _reg(aPROMO);
        uint256 mid = _mkt(aCRE, 3);
        vm.warp(aT0 + 1 hours);
        assertEq(_buy(aBOB, mid, 0, aX, aUNREG), address(0), "unregistered address: recorded as zero");
        assertEq(_buy(aCAROL, mid, 1, aX, address(0)), address(0), "zero address: recorded as zero");
        assertEq(_posView(mid, aBOB, 0, 0).P, aX, "unregistered: position under pid=0");
        _assertNoPromoAnywhere(mid, 3);
        // Registering after the buy does not apply retroactively
        uint32 pidU = _reg(aUNREG);
        _assertNoPromoFor(mid, aUNREG, 3);
        assertEq(_posView(mid, aBOB, 0, pidU).P, 0, "later registration is not retroactive");
        assertFalse(_hasPromoRaw(mid), "later registration does not set hasPromo");

        vm.warp(aT0 + 2 hours);
        assertEq(_buy(aDAVE, mid, 1, aX, aPROMO), aPROMO, "registered promoter: event records the promoter");
        assertTrue(_hasPromoRaw(mid), "raw slot: hasPromo set");
        assertTrue(_hasPromoView(mid), "claimInputs: hasPromo set");
        assertEq(_sl(_promoSlot(mid, 1, pidP)) & type(uint128).max, aX, "raw slot: Promo.Wr = buy amount");
        assertEq(_sl(_optSlot(mid, 1) + 2) >> 128, aX, "raw slot: Opt.Wp = buy amount");
        assertEq(_posView(mid, aDAVE, 1, pidP).P, aX, "position under pid=promoter");
        assertEq(_posView(mid, aDAVE, 1, 0).P, 0, "nothing under pid=0");
        assertEq(_promoOpt(mid, aPROMO, 1).Wr, aX, "promoterOption.Wr");

        _report(mid, aCRE, 0);
        _toLocked(mid);
        assertEq(_status(aCRE, ItemKind.CREATOR_FEE, mid, 0, 0), NOT_READY_, "real promoter: NOT_READY before finalize");
        _claimReverts(aCRE, _item(ItemKind.CREATOR_FEE, mid, 0, 0), SEL_NOT_CLAIMABLE, "claim before finalize reverts");
        _finalizeAll(mid, 3);
        _s3Amounts(mid, pidP);
    }

    function _s3Amounts(uint256 mid, uint32 pidP) private {
        uint256 num = _w(mid, aDAVE, 1, pidP);
        uint256 den = num + _w(mid, aBOB, 0, 0) + _w(mid, aCAROL, 1, 0);
        assertTrue(num != 0 && den > num, "precondition: numerator nonzero, denominator larger");
        _assertWeights(mid, num, den);
        // Gross pool 3000, winning principal 1000: protocol fee 300, cF 120, Hf 30; minted 20000, uC 2000, Hu 500
        Exp memory x = _expOption(3 * aX, aX, 20_000e18);
        assertEq(x.Hf, 30e18, "Hf");
        assertEq(x.Hu, 500e18, "Hu");
        _assertFlow(_settle(mid), x);
        _assertRecord(mid, x, Mode.OPTION, _w(mid, aBOB, 0, 0));
        Receipt memory rc = _claim1(aPROMO, ItemKind.REFERRAL, mid, 1, 0);
        assertEq(rc.stableTotal, _fl(x.Hf, num, den), "promoter = floor(10% of protocol fee x ratio)");
        assertEq(rc.unrigTotal, _fl(x.Hu, num, den), "promoter = floor(2.5% of minting x ratio)");
        rc = _claim1(aCRE, ItemKind.CREATOR_FEE, mid, 0, 0);
        assertEq(rc.stableTotal, x.cF - _ce(x.Hf, num, den), "creator = 40% - ceil(10% x ratio)");
        assertEq(rc.unrigTotal, x.uC - _ce(x.Hu, num, den), "creator = 10% - ceil(2.5% x ratio)");
    }

    struct S4 {
        uint256 mid;
        uint32 pidP;
        uint256 cashB;
        uint256 frB;
        uint256 cashC;
        uint256 frC;
        uint256 num;
        uint256 den;
        uint256 gw;
        uint32 pidC;
        uint256 numP;
        uint256 wC;
    }

    /// S4 Mixed: real promoter + buyer self-promotion + creator named + none, plus a partial exit from the
    /// real-promoter position and from the self-promoted position.
    /// Real promoter's ratio = its weight ÷ whole-market weight; self-promoted weight (including weight frozen at exit)
    /// stays in the denominator and is not in the numerator.
    /// Naming the creator is real promotion (the creator is a second promoter): that weight is in the numerator, and
    /// the creator also claims its promoter share.
    function test_mixed_market_ratio_uses_whole_market_denominator() public {
        S4 memory s;
        s.pidP = _reg(aPROMO);
        _reg(aCAROL);
        s.pidC = _reg(aCRE);
        s.mid = _mkt(aCRE, 3);
        vm.warp(aT0 + 1 hours);
        assertEq(_buy(aBOB, s.mid, 0, aX, aPROMO), aPROMO, "BOB via real promoter");
        vm.warp(aT0 + 2 hours);
        assertEq(_buy(aCAROL, s.mid, 1, 2 * aX, aCAROL), address(0), "CAROL names herself");
        vm.warp(aT0 + 3 hours);
        assertEq(_buy(aDAVE, s.mid, 2, aX, aCRE), aCRE, "DAVE names the creator: creator recorded");
        vm.warp(aT0 + 2 days);
        assertEq(_buy(aERIN, s.mid, 0, aX / 2, address(0)), address(0), "ERIN names none");
        vm.warp(aT0 + 5 days);
        (s.cashB, s.frB) = _exit(aBOB, s.mid, 0, s.pidP, aX / 4);
        vm.warp(aT0 + 6 days);
        (s.cashC, s.frC) = _exit(aCAROL, s.mid, 1, 0, aX);
        assertTrue(s.frB != 0 && s.frC != 0, "precondition: both exits froze some weight");
        _report(s.mid, aCRE, 0);
        _toLocked(s.mid);
        assertEq(_status(aCRE, ItemKind.CREATOR_FEE, s.mid, 0, 0), NOT_READY_, "real promoter: must wait for finalize");
        _finalizeAll(s.mid, 3);

        s.gw = _w(s.mid, aBOB, 0, s.pidP) + _w(s.mid, aERIN, 0, 0);
        s.numP = _w(s.mid, aBOB, 0, s.pidP) + s.frB;
        s.wC = _w(s.mid, aDAVE, 2, s.pidC);
        assertEq(_w(s.mid, aDAVE, 2, 0), 0, "DAVE's position is under the creator's pid, not pid=0");
        s.num = s.numP + s.wC;
        s.den = s.gw + _w(s.mid, aCAROL, 1, 0) + s.wC + s.frB + s.frC;
        _assertWeights(s.mid, s.num, s.den);
        assertEq(
            _promoOpt(s.mid, aPROMO, 0).weight, s.numP, "promoter's option weight = position weight + frozen weight"
        );
        assertEq(
            _promoOpt(s.mid, aCRE, 2).weight, s.wC, "creator as promoter: option 2 weight = DAVE's position weight"
        );
        _assertNoPromoFor(s.mid, aCAROL, 3);
        _s4Money(s);
    }

    function _s4Money(S4 memory s) private {
        uint256 gross = (aX + 2 * aX + aX + aX / 2) - s.cashB - s.cashC;
        MarketInfo memory mv = _mktView(s.mid);
        assertEq(mv.totalPrincipal + mv.penaltyPool, gross, "gross pool = buys - exit proceeds");
        Exp memory x = _expOption(gross, (aX - aX / 4) + aX / 2, mv.reserved - _optView(s.mid, 0).bucket);
        Flow memory f = _settle(s.mid);
        _assertFlow(f, x);
        _assertRecord(s.mid, x, Mode.OPTION, s.gw);
        uint256 paid = f.stake + f.treStable;
        Receipt memory rc = _claim1(aPROMO, ItemKind.REFERRAL, s.mid, 0, 0);
        assertEq(rc.stableTotal, _fl(x.Hf, s.numP, s.den), "real promoter = floor(10% x its weight / market weight)");
        assertEq(rc.unrigTotal, _fl(x.Hu, s.numP, s.den), "real promoter minting = floor(2.5% x ratio)");
        paid += rc.stableTotal;
        rc = _claim1(aCRE, ItemKind.CREATOR_FEE, s.mid, 0, 0);
        assertEq(
            rc.stableTotal, x.cF - _ce(x.Hf, s.num, s.den), "creator = 40% - ceil(10% x both promoters' combined ratio)"
        );
        assertEq(rc.unrigTotal, x.uC - _ce(x.Hu, s.num, s.den), "creator minting = 10% - ceil(2.5% x combined ratio)");
        paid += rc.stableTotal;
        rc = _claim1(aCRE, ItemKind.REFERRAL, s.mid, 2, 0);
        assertEq(rc.stableTotal, _fl(x.Hf, s.wC, s.den), "creator as promoter (option 2) = floor(10% x ratio)");
        assertEq(rc.unrigTotal, _fl(x.Hu, s.wC, s.den), "creator as promoter, minting = floor(2.5% x ratio)");
        paid += rc.stableTotal;
        rc = _claim1(aBOB, ItemKind.POSITION, s.mid, 0, s.pidP);
        assertEq(rc.stableTotal, (aX - aX / 4) + _fl(_w(s.mid, aBOB, 0, s.pidP), x.D, s.gw), "BOB principal + profit");
        paid += rc.stableTotal;
        rc = _claim1(aERIN, ItemKind.POSITION, s.mid, 0, 0);
        assertEq(rc.stableTotal, aX / 2 + _fl(_w(s.mid, aERIN, 0, 0), x.D, s.gw), "ERIN principal + profit");
        paid += rc.stableTotal;
        assertEq(_claim1(aCRE, ItemKind.CREATOR_BOND, s.mid, 0, 0).stableTotal, 100e18, "creator bond");
        // Conservation: what every party received + dust left in the pool = gross pool
        assertEq(paid + _bal(E.stable, address(E.m)), gross, "all payouts + pool balance = gross pool");
        assertLe(_bal(E.stable, address(E.m)), 8, "only rounding dust left in the pool");
        assertLe(_bal(E.unrig, address(E.m)), 8, "only rounding dust left of minting");
    }

    /// S5 A buyer who self-promoted, and market A's creator, earn as usual when promoting another market.
    /// In market A, BOB both self-promotes and brings in CAROL: only CAROL's position is in his numerator
    function test_self_promoter_and_creator_earn_normally_elsewhere() public {
        _reg(aBOB);
        _reg(aCRE);
        uint256 mA = _mkt(aCRE, 3);
        uint256 mB = _mkt(aCRE2, 3);
        vm.warp(aT0 + 1 hours);
        assertEq(_buy(aBOB, mA, 0, aX, aBOB), address(0), "A: BOB names himself");
        assertEq(_buy(aCAROL, mA, 1, aX, aBOB), aBOB, "A: CAROL via BOB (real promoter)");
        assertEq(_buy(aDAVE, mB, 0, aX, aBOB), aBOB, "B: DAVE via BOB");
        assertEq(_buy(aERIN, mB, 1, aX, aCRE), aCRE, "B: ERIN via A's creator (a normal promoter in B)");
        assertEq(_buy(aBOB, mB, 0, aX, aCRE), aCRE, "B: BOB via A's creator");
        _report(mA, aCRE, 0);
        _report(mB, aCRE2, 0);
        _toLocked(mA);
        _toLocked(mB);
        _finalizeAll(mA, 3);
        _finalizeAll(mB, 3);
        _s5A(mA);
        _s5B(mB);
    }

    function _s5A(uint256 mA) private {
        uint32 pidB = E.admin.promoterId(aBOB);
        uint256 num = _w(mA, aCAROL, 1, pidB);
        uint256 den = num + _w(mA, aBOB, 0, 0);
        _assertWeights(mA, num, den);
        assertEq(_promoOpt(mA, aBOB, 0).weight, 0, "A: BOB's own buy is not in his referral record");
        Exp memory x = _expOption(2 * aX, aX, 10_000e18);
        assertEq(_status(aBOB, ItemKind.REFERRAL, mA, 0, 0), NOTHING_, "A: BOB has nothing owed on option 0");
        Receipt memory rc = _claim1(aBOB, ItemKind.REFERRAL, mA, 1, 0);
        assertEq(rc.stableTotal, _fl(x.Hf, num, den), "A: BOB's share counts only CAROL's buy");
        assertEq(rc.unrigTotal, _fl(x.Hu, num, den), "A: BOB's minting counts only CAROL's buy");
        assertEq(rc.stableTotal, 7.5e18, "A: 15 x 1/2 = 7.5");
        rc = _claim1(aCRE, ItemKind.CREATOR_FEE, mA, 0, 0);
        assertEq(rc.stableTotal, x.cF - _ce(x.Hf, num, den), "A: creator loses only the share BOB really brought in");
        assertEq(rc.unrigTotal, x.uC - _ce(x.Hu, num, den), "A: same for creator minting");
    }

    function _s5B(uint256 mB) private {
        uint32 pidB = E.admin.promoterId(aBOB);
        uint32 pidC = E.admin.promoterId(aCRE);
        uint256 wD = _w(mB, aDAVE, 0, pidB);
        uint256 wE = _w(mB, aERIN, 1, pidC);
        uint256 wBb = _w(mB, aBOB, 0, pidC);
        uint256 den = wD + wE + wBb;
        _assertWeights(mB, den, den);
        // Gross pool 3000, winning principal 2000: protocol fee 150, Hf 15; minted 10000, Hu 250
        Exp memory x = _expOption(3 * aX, 2 * aX, 10_000e18);
        Receipt memory rc = _claim1(aBOB, ItemKind.REFERRAL, mB, 0, 0);
        assertEq(rc.stableTotal, _fl(x.Hf, wD, den), "B: BOB is paid as a promoter as usual");
        assertEq(rc.unrigTotal, _fl(x.Hu, wD, den), "B: BOB's minting as usual");
        assertTrue(rc.stableTotal != 0 && rc.unrigTotal != 0, "B: BOB does get something");
        ClaimItem[] memory items = new ClaimItem[](2);
        items[0] = ClaimItem(uint8(ItemKind.REFERRAL), mB, 0, 0);
        items[1] = ClaimItem(uint8(ItemKind.REFERRAL), mB, 1, 0);
        rc = _claim(aCRE, items);
        assertEq(
            rc.stableTotal, _fl(x.Hf, wBb, den) + _fl(x.Hf, wE, den), "B: A's creator is paid as a promoter as usual"
        );
        assertEq(rc.unrigTotal, _fl(x.Hu, wBb, den) + _fl(x.Hu, wE, den), "B: minting as usual");
        rc = _claim1(aCRE2, ItemKind.CREATOR_FEE, mB, 0, 0);
        assertEq(rc.stableTotal, x.cF - x.Hf, "B: fully promoted, creator = 40% - 10% = 30%");
        assertEq(rc.unrigTotal, x.uC - x.Hu, "B: creator minting = 10% - 2.5% = 7.5%");
        assertEq(rc.stableTotal, 45e18, "B: 150 x 30% = 45");
        assertEq(rc.unrigTotal, 750e18, "B: 10000 x 7.5% = 750");
    }

    /// S6 The same holds on the other two pay-in rails: native ETH into an ETH-denominated market, and USDC into a
    /// STABLE-denominated market. A buyer naming themselves is recorded as zero; naming the creator records the
    /// creator, who claims under each identity separately
    function test_self_promo_on_eth_and_usdc_rails() public {
        uint32 pidB = _reg(aBOB);
        uint32 pidC = _reg(aCRE);
        _reg(aPROMO);
        uint256 mE = _mktAsset(aCRE, 1, 3);
        uint256 mU = _mkt(aCRE, 3);
        vm.warp(aT0 + 1 hours);
        _freshenFeed();
        vm.deal(aBOB, 10 ether);
        vm.deal(aCAROL, 10 ether);
        vm.deal(aDAVE, 10 ether);
        assertEq(_buyVia(aBOB, mE, 0, 1 ether, aBOB, PayIn.ETH), address(0), "ETH: buyer names self, recorded as zero");
        assertEq(_buyVia(aCAROL, mE, 1, 1 ether, aCRE, PayIn.ETH), aCRE, "ETH: creator named, creator recorded");
        assertEq(_posView(mE, aBOB, 0, 0).P, 1 ether, "ETH: position under pid=0");
        assertEq(_posView(mE, aBOB, 0, pidB).P, 0, "ETH: nothing under pid=BOB");
        assertEq(_posView(mE, aCAROL, 1, pidC).P, 1 ether, "ETH: CAROL's position under the creator's pid");
        assertTrue(_mktView(mE).reserved != 0, "precondition: the ETH market did reserve minting quota");
        _assertNoPromoFor(mE, aBOB, 3);
        assertTrue(_hasPromoRaw(mE), "ETH: creator as promoter sets hasPromo");
        _fundUsdc(aBOB, 1_000e6);
        _fundUsdc(aCAROL, 1_000e6);
        assertEq(_buyVia(aBOB, mU, 0, aX, aBOB, PayIn.USDC), address(0), "USDC: buyer names self, recorded as zero");
        _assertNoPromoAnywhere(mU, 3);
        assertEq(_buyVia(aCAROL, mU, 1, aX, aCRE, PayIn.USDC), aCRE, "USDC: creator named, creator recorded");
        assertTrue(_hasPromoRaw(mU), "USDC: creator as promoter sets hasPromo");
        _assertNoPromoFor(mU, aBOB, 3);
        // Control: another promoter on the same rail is recorded as usual
        assertEq(_buyVia(aDAVE, mE, 1, 1 ether, aPROMO, PayIn.ETH), aPROMO, "ETH: real promoter as usual");

        _report(mE, aCRE, 0);
        _report(mU, aCRE, 0);
        _toLocked(mU);
        // USDC market: the creator is the promoter, so the creator's share waits for finalize; the two identities
        // together get the no-promoter full share, short by at most the rounding remainder
        assertEq(
            _status(aCRE, ItemKind.CREATOR_FEE, mU, 0, 0),
            NOT_READY_,
            "USDC market: creator as promoter waits for finalize"
        );
        _finalizeAll(mU, 3);
        _s6Usdc(mU, pidC);
        _finalizeAll(mE, 3);
        _s6Eth(mE, pidC);
    }

    function _s6Usdc(uint256 mU, uint32 pidC) private {
        uint256 wC = _w(mU, aCAROL, 1, pidC);
        uint256 den = wC + _w(mU, aBOB, 0, 0);
        _assertWeights(mU, wC, den);
        // Gross pool 2000, winning principal 1000: protocol fee 150, cF 60, Hf 15; minting uC 1000, Hu 250
        Receipt memory rc = _claim1(aCRE, ItemKind.CREATOR_FEE, mU, 0, 0);
        Receipt memory rr = _claim1(aCRE, ItemKind.REFERRAL, mU, 1, 0);
        assertEq(rc.stableTotal, 60e18 - _ce(15e18, wC, den), "USDC market: creator share = 40% - ceil(10% x ratio)");
        assertEq(rr.stableTotal, _fl(15e18, wC, den), "USDC market: referral share = floor(10% x ratio)");
        assertEq(rc.unrigTotal, 1_000e18 - _ce(250e18, wC, den), "USDC market: creator minting");
        assertEq(rr.unrigTotal, _fl(250e18, wC, den), "USDC market: referral minting");
        assertApproxAbs(
            rc.stableTotal + rr.stableTotal, 60e18, 1, "USDC market: both shares = full 40%, off by 0 or 1 wei"
        );
        assertApproxAbs(
            rc.unrigTotal + rr.unrigTotal, 1_000e18, 1, "USDC market: minting total = full 10%, off by 0 or 1 wei"
        );
        assertLe(rc.stableTotal + rr.stableTotal, 60e18, "USDC market: total not above the full share");
    }

    function _s6Eth(uint256 mE, uint32 pidC) private {
        uint256 wP = _w(mE, aDAVE, 1, E.admin.promoterId(aPROMO));
        uint256 wC = _w(mE, aCAROL, 1, pidC);
        uint256 den = wP + wC + _w(mE, aBOB, 0, 0);
        _assertWeights(mE, wP + wC, den);
        // Gross pool 3 ETH, winning principal 1 ETH: protocol fee 0.3 ETH, cF 0.12, Hf 0.03
        Receipt memory rc = _claim1(aCRE, ItemKind.CREATOR_FEE, mE, 0, 0);
        assertEq(
            rc.ethTotal,
            0.12 ether - _ce(0.03 ether, wP + wC, den),
            "ETH market: creator = 40% - ceil(10% x both promoters' combined ratio)"
        );
        rc = _claim1(aCRE, ItemKind.REFERRAL, mE, 1, 0);
        assertEq(rc.ethTotal, _fl(0.03 ether, wC, den), "ETH market: creator as promoter = floor(10% x ratio)");
        rc = _claim1(aPROMO, ItemKind.REFERRAL, mE, 1, 0);
        assertEq(rc.ethTotal, _fl(0.03 ether, wP, den), "ETH market: promoter = floor(10% x ratio)");
    }

    // ===== 2. Split ratios =====

    /// R1 Normal settlement, promoter weight ratio = 1: each party gets its exact share, funds and minting are both
    /// conserved, and Early Rewards are proportional to the minting claimed
    function test_normal_settlement_full_promotion_exact_split() public {
        _reg(aPROMO);
        uint256 mid = _mkt(aCRE, 3);
        vm.warp(aT0 + 1 hours);
        _buy(aBOB, mid, 0, aX, aPROMO);
        _buy(aCAROL, mid, 1, aX, aPROMO);
        _report(mid, aCRE, 0);
        _toLocked(mid);
        _finalizeAll(mid, 3);
        Exp memory x = _expOption(2 * aX, aX, 10_000e18);
        Flow memory f = _settle(mid);
        _assertFlow(f, x);
        assertEq(f.stake, 60e18, "staking pool 150 x 40%");
        assertEq(f.treStable, 30e18, "Treasury 150 x 20%");
        assertEq(f.treUnrig, 1_500e18, "Treasury minting 15%");
        assertEq(f.teamUnrig, 500e18, "Founding Team minting 5%");
        assertEq(f.minted, 10_000e18, "amount minted = profit pool x 10");
        _r1Claims(mid, x, f);
    }

    function _r1Claims(uint256 mid, Exp memory x, Flow memory f) private {
        uint256 eIn = E.m.claimInputs(mid, address(0), uint8(InputKind.CREATOR), 0, 0).earlyIn;
        assertEq(eIn, (x.uB + x.uC) * 625 / 100, "Early Rewards = participants' minting x 6.25");
        ClaimItem[] memory items = new ClaimItem[](2);
        items[0] = ClaimItem(uint8(ItemKind.REFERRAL), mid, 0, 0);
        items[1] = ClaimItem(uint8(ItemKind.REFERRAL), mid, 1, 0);
        Receipt memory rp = _claim(aPROMO, items);
        assertEq(rp.stableTotal, 15e18, "promoter = 10% of protocol fee = 15");
        assertEq(rp.unrigTotal, 250e18, "promoter = 2.5% of minting = 250");
        assertEq(rp.earlyTotal, 250e18 * 625 / 100, "promoter's Early Rewards follow its minting");
        Receipt memory rc = _claim1(aCRE, ItemKind.CREATOR_FEE, mid, 0, 0);
        assertEq(rc.stableTotal, 45e18, "creator = 30% of protocol fee = 45");
        assertEq(rc.unrigTotal, 750e18, "creator = 7.5% of minting = 750");
        assertEq(rc.earlyTotal, 750e18 * 625 / 100, "creator's Early Rewards follow its minting");
        Receipt memory rb = _claim1(aBOB, ItemKind.POSITION, mid, 0, E.admin.promoterId(aPROMO));
        assertEq(rb.stableTotal, 1_850e18, "winner = principal 1000 + profit 850");
        assertEq(rb.unrigTotal, 7_000e18, "trader = 70% of minting");
        assertEq(rb.earlyTotal, 7_000e18 * 625 / 100, "trader's Early Rewards");
        // Conservation
        assertEq(f.stake + f.treStable + rp.stableTotal + rc.stableTotal + rb.stableTotal, x.gross, "funds conserved");
        assertEq(f.treUnrig + f.teamUnrig + rp.unrigTotal + rc.unrigTotal + rb.unrigTotal, x.mint, "minting conserved");
        assertEq(rp.earlyTotal + rc.earlyTotal + rb.earlyTotal, eIn, "Early Rewards conserved");
        assertEq(_claim1(aCRE, ItemKind.CREATOR_BOND, mid, 0, 0).stableTotal, 100e18, "creator bond");
        assertEq(_bal(E.stable, address(E.m)), 0, "nothing left in the pool");
        assertEq(_bal(E.unrig, address(E.m)), 0, "no minting left");
    }

    struct R2 {
        uint256 mid;
        uint32 pidP;
        uint256 cashD;
        uint256 frD;
        uint256 cashC;
        uint256 frC;
    }

    /// R2 Winner weight 0 (no opposing principal while the winner held): the protocol fee is split as usual, the
    /// profit remainder goes to the Treasury, nothing is minted
    function test_winner_weight_zero_split() public {
        R2 memory s;
        s.pidP = _reg(aPROMO);
        s.mid = _mkt(aCRE, 3);
        vm.warp(aT0 + 1 hours);
        _buy(aDAVE, s.mid, 1, aX, aPROMO);
        _buy(aCAROL, s.mid, 2, aX, aPROMO);
        vm.warp(aT0 + 10 days);
        (s.cashD, s.frD) = _exit(aDAVE, s.mid, 1, s.pidP, aX);
        (s.cashC, s.frC) = _exit(aCAROL, s.mid, 2, s.pidP, aX);
        vm.warp(aT0 + 20 days);
        _buy(aBOB, s.mid, 0, aX, aPROMO);
        _report(s.mid, aCRE, 0);
        _toLocked(s.mid);
        _finalizeAll(s.mid, 3);
        assertEq(_w(s.mid, aBOB, 0, s.pidP), 0, "precondition: winner weight is 0");
        uint256 pen = 2 * aX - s.cashD - s.cashC;
        assertTrue(pen != 0 && s.frD + s.frC != 0, "precondition: some penalty and some frozen weight");
        _assertWeights(s.mid, s.frD + s.frC, s.frD + s.frC);
        Exp memory x = _expGwZero(aX + pen, aX);
        Flow memory f = _settle(s.mid);
        _assertFlow(f, x);
        assertEq(f.minted, 0, "nothing minted");
        _assertRecord(s.mid, x, Mode.OPTION, 0);
        _r2Claims(s, x, f);
    }

    function _r2Claims(R2 memory s, Exp memory x, Flow memory f) private {
        uint256 den = s.frD + s.frC;
        Receipt memory r1 = _claimIfOwed(aPROMO, ItemKind.REFERRAL, s.mid, 1, 0);
        Receipt memory r2 = _claimIfOwed(aPROMO, ItemKind.REFERRAL, s.mid, 2, 0);
        assertEq(r1.stableTotal, _fl(x.Hf, s.frD, den), "promoter, option 1 = floor(10% x ratio)");
        assertEq(r2.stableTotal, _fl(x.Hf, s.frC, den), "promoter, option 2 = floor(10% x ratio)");
        assertEq(r1.unrigTotal + r2.unrigTotal, 0, "no promoter minting");
        assertEq(_status(aPROMO, ItemKind.REFERRAL, s.mid, 0, 0), NOTHING_, "option 0 weight 0: nothing owed");
        Receipt memory rc = _claimIfOwed(aCRE, ItemKind.CREATOR_FEE, s.mid, 0, 0);
        assertEq(rc.stableTotal, x.cF - x.Hf, "ratio 1: creator = 40% - 10%");
        assertEq(rc.unrigTotal, 0, "no creator minting");
        Receipt memory rb = _claim1(aBOB, ItemKind.POSITION, s.mid, 0, s.pidP);
        assertEq(rb.stableTotal, aX, "winner gets back only principal");
        assertEq(rb.unrigTotal, 0, "no winner minting");
        uint256 paid = f.stake + f.treStable + r1.stableTotal + r2.stableTotal + rc.stableTotal + rb.stableTotal;
        assertEq(_claim1(aCRE, ItemKind.CREATOR_BOND, s.mid, 0, 0).stableTotal, 100e18, "creator bond");
        assertEq(paid + _bal(E.stable, address(E.m)), x.gross, "all payouts + pool balance = gross pool");
        assertLe(_bal(E.stable, address(E.m)), 6, "only rounding dust left in the pool");
        assertEq(_mktView(s.mid).reserved, 0, "all reservation released");
    }

    /// R3 Four zero-winner cases: promoter weight ratio 1 (Treasury 88%, staking pool 6%, creator 4.5%,
    /// promoter 1.5%); no promoter, and buyer self-promotion only (creator 6%, claimable before finalize);
    /// creator as promoter, ratio 1 (creator 4.5% + referral 1.5% = 6%, waits for finalize)
    function test_zero_winner_shares_of_gross_pool() public {
        _reg(aPROMO);
        _reg(aBOB);
        _reg(aCRE);
        _reg(aCAROL);
        uint256 mA = _mkt(aCRE, 3);
        uint256 mB = _mkt(aCRE, 3);
        uint256 mC = _mkt(aCRE, 3);
        uint256 mD = _mkt(aCRE, 3);
        vm.warp(aT0 + 1 hours);
        _buy(aBOB, mA, 0, aX, aPROMO);
        _buy(aCAROL, mA, 1, aX, aPROMO);
        _buy(aBOB, mB, 0, aX, address(0));
        _buy(aCAROL, mB, 1, aX, address(0));
        assertEq(_buy(aBOB, mC, 0, aX, aBOB), address(0), "C: BOB names himself");
        assertEq(_buy(aCAROL, mC, 1, aX, aCAROL), address(0), "C: CAROL names herself");
        assertEq(_buy(aBOB, mD, 0, aX, aCRE), aCRE, "D: BOB names the creator, recorded");
        assertEq(_buy(aCAROL, mD, 1, aX, aCRE), aCRE, "D: CAROL names the creator, recorded");
        _report(mA, aCRE, 2);
        _report(mB, aCRE, 2);
        _report(mC, aCRE, 2);
        _report(mD, aCRE, 2);
        _toLocked(mA);
        Exp memory x = _expZeroWinner(2 * aX);
        // B and C settle and claim without finalize
        _r3NoPromo(mB, x);
        _r3NoPromo(mC, x);
        _r3CreatorPromo(mD, x);
        _finalizeAll(mA, 3);
        Flow memory f = _settle(mA);
        _assertFlow(f, x);
        _assertRecord(mA, x, Mode.ZERO_WINNER, 0);
        assertEq(f.stake, 120e18, "staking pool = 6% of gross pool");
        assertEq(f.treStable, 1_760e18, "Treasury = 88% of gross pool");
        ClaimItem[] memory items = new ClaimItem[](2);
        items[0] = ClaimItem(uint8(ItemKind.REFERRAL), mA, 0, 0);
        items[1] = ClaimItem(uint8(ItemKind.REFERRAL), mA, 1, 0);
        Receipt memory rp = _claim(aPROMO, items);
        assertEq(rp.stableTotal, 30e18, "promoter = 1.5% of gross pool");
        assertEq(rp.unrigTotal, 0, "zero winners: nothing minted");
        Receipt memory rc = _claim1(aCRE, ItemKind.CREATOR_FEE, mA, 0, 0);
        assertEq(rc.stableTotal, 90e18, "creator = 4.5% of gross pool");
        assertEq(f.stake + f.treStable + rp.stableTotal + rc.stableTotal, 2 * aX, "funds conserved");
        assertEq(
            _status(aBOB, ItemKind.POSITION, mA, 0, E.admin.promoterId(aPROMO)),
            NOTHING_,
            "zero winners: position nothing owed"
        );
    }

    function _r3CreatorPromo(uint256 mid, Exp memory x) private {
        assertTrue(_hasPromoRaw(mid), "D: creator as promoter sets hasPromo");
        assertEq(_status(aCRE, ItemKind.CREATOR_FEE, mid, 0, 0), NOT_READY_, "D: waits for finalize");
        _finalizeAll(mid, 3);
        Flow memory f = _settle(mid);
        _assertFlow(f, x);
        _assertRecord(mid, x, Mode.ZERO_WINNER, 0);
        Receipt memory rc = _claim1(aCRE, ItemKind.CREATOR_FEE, mid, 0, 0);
        assertEq(rc.stableTotal, 90e18, "D: creator share = 4.5% of gross pool");
        ClaimItem[] memory items = new ClaimItem[](2);
        items[0] = ClaimItem(uint8(ItemKind.REFERRAL), mid, 0, 0);
        items[1] = ClaimItem(uint8(ItemKind.REFERRAL), mid, 1, 0);
        Receipt memory rp = _claim(aCRE, items);
        assertEq(rp.stableTotal, 30e18, "D: referral share = 1.5% of gross pool");
        assertEq(
            rc.stableTotal + rp.stableTotal, 120e18, "D: both shares = the no-promoter 6%; exact to the wei at ratio 1"
        );
        assertEq(rc.unrigTotal + rp.unrigTotal, 0, "zero winners: nothing minted");
        assertEq(f.stake + f.treStable + rc.stableTotal + rp.stableTotal, 2 * aX, "funds conserved");
    }

    function _r3NoPromo(uint256 mid, Exp memory x) private {
        _assertNoPromoAnywhere(mid, 3);
        Flow memory f = _settle(mid);
        _assertFlow(f, x);
        _assertRecord(mid, x, Mode.ZERO_WINNER, 0);
        assertEq(f.minted, 0, "zero winners: nothing minted");
        Receipt memory rc = _claim1(aCRE, ItemKind.CREATOR_FEE, mid, 0, 0);
        assertEq(rc.stableTotal, 120e18, "no promoter: creator = 6% of gross pool (not finalized)");
        assertEq(rc.unrigTotal, 0, "zero winners: nothing minted");
        assertEq(f.stake + f.treStable + rc.stableTotal, 2 * aX, "funds conserved");
    }

    struct R4 {
        uint256 mid;
        uint32 p1;
        uint32 p2;
        uint256 b;
        uint256 c;
        uint256 d;
        uint256 e;
        uint256 wB;
        uint256 wE;
        uint256 den;
    }

    /// R4 Amounts that do not divide evenly: Hf and Hu round down; promoter shares round down and the creator's
    /// deduction rounds up; dust stays in the pool
    function test_rounding_directions_and_dust_stay_in_pool() public {
        R4 memory s;
        s.p1 = _reg(aPROMO);
        s.p2 = _reg(aPROMO2);
        _reg(aDAVE);
        s.mid = _mkt(aCRE, 3);
        s.b = 1_000e18 + 3;
        s.c = 777e18 + 777;
        s.d = 333e18 + 1;
        s.e = 123_456_789;
        vm.warp(aT0 + 1 hours);
        _buy(aBOB, s.mid, 0, s.b, aPROMO);
        vm.warp(aT0 + 2 hours);
        _buy(aCAROL, s.mid, 1, s.c, address(0));
        vm.warp(aT0 + 3 days);
        assertEq(_buy(aDAVE, s.mid, 1, s.d, aDAVE), address(0), "DAVE names himself");
        vm.warp(aT0 + 5 days);
        _buy(aERIN, s.mid, 0, s.e, aPROMO2);
        _report(s.mid, aCRE, 0);
        _toLocked(s.mid);
        _finalizeAll(s.mid, 3);
        s.wB = _w(s.mid, aBOB, 0, s.p1);
        s.wE = _w(s.mid, aERIN, 0, s.p2);
        s.den = s.wB + s.wE + _w(s.mid, aCAROL, 1, 0) + _w(s.mid, aDAVE, 1, 0);
        _assertWeights(s.mid, s.wB + s.wE, s.den);
        Exp memory x = _expOption(s.b + s.c + s.d + s.e, s.b + s.e, 10 * (s.c + s.d));
        assertTrue(x.fee % 10 != 0 && x.mint % 40 != 0, "precondition: neither 10% nor 2.5% divides evenly");
        Flow memory f = _settle(s.mid);
        _assertFlow(f, x);
        _assertRecord(s.mid, x, Mode.OPTION, s.wB + s.wE);
        _r4Claims(s, x, f);
    }

    struct R4C {
        uint256 num;
        uint256 pS; // protocol fee claimed by the two promoters
        uint256 pU; // minting claimed by the two promoters
        uint256 cS;
        uint256 tS; // funds claimed by the two winners
        uint256 tU; // minting claimed by the two winners
    }

    function _r4Claims(R4 memory s, Exp memory x, Flow memory f) private {
        R4C memory c;
        c.num = s.wB + s.wE;
        Receipt memory r = _claim1(aPROMO, ItemKind.REFERRAL, s.mid, 0, 0);
        assertEq(r.stableTotal, _fl(x.Hf, s.wB, s.den), "promoter 1 rounds down");
        assertEq(r.unrigTotal, _fl(x.Hu, s.wB, s.den), "promoter 1 minting rounds down");
        c.pS = r.stableTotal;
        c.pU = r.unrigTotal;
        r = _claimIfOwed(aPROMO2, ItemKind.REFERRAL, s.mid, 0, 0);
        assertEq(r.stableTotal, _fl(x.Hf, s.wE, s.den), "promoter 2 rounds down");
        assertEq(r.unrigTotal, _fl(x.Hu, s.wE, s.den), "promoter 2 minting rounds down");
        c.pS += r.stableTotal;
        c.pU += r.unrigTotal;
        r = _claim1(aCRE, ItemKind.CREATOR_FEE, s.mid, 0, 0);
        assertEq(r.stableTotal, x.cF - _ce(x.Hf, c.num, s.den), "creator deduction rounds up");
        assertEq(r.unrigTotal, x.uC - _ce(x.Hu, c.num, s.den), "creator minting deduction rounds up");
        c.cS = r.stableTotal;
        r = _claim1(aBOB, ItemKind.POSITION, s.mid, 0, s.p1);
        assertEq(r.stableTotal, s.b + _fl(s.wB, x.D, c.num), "BOB principal + floor(profit)");
        assertEq(r.unrigTotal, _fl(s.wB, x.uB, c.num), "BOB floor(minting)");
        c.tS = r.stableTotal;
        c.tU = r.unrigTotal;
        r = _claimIfOwed(aERIN, ItemKind.POSITION, s.mid, 0, s.p2);
        assertEq(r.stableTotal, s.e + _fl(s.wE, x.D, c.num), "ERIN principal + floor(profit)");
        assertEq(r.unrigTotal, _fl(s.wE, x.uB, c.num), "ERIN floor(minting)");
        c.tS += r.stableTotal;
        c.tU += r.unrigTotal;
        assertEq(_claim1(aCRE, ItemKind.CREATOR_BOND, s.mid, 0, 0).stableTotal, 100e18, "creator bond");
        _r4Dust(s, x, f, c);
    }

    /// Where the dust goes: all of it stays in Markets
    function _r4Dust(R4 memory s, Exp memory x, Flow memory f, R4C memory c) private view {
        uint256 dust = (x.fee - x.cF - x.stake - x.tre) + (_ce(x.Hf, c.num, s.den) - c.pS) + (x.D - (c.tS - s.b - s.e));
        assertEq(_bal(E.stable, address(E.m)), dust, "pool balance = sum of the three rounding dusts");
        assertLe(dust, 6, "dust is at most a few wei");
        assertEq(f.stake + f.treStable + c.pS + c.cS + c.tS + dust, x.gross, "all payouts + dust = gross pool");
        uint256 uDust = (_ce(x.Hu, c.num, s.den) - c.pU) + (x.uB - c.tU);
        assertEq(_bal(E.unrig, address(E.m)), uDust, "minting left in Markets = rounding dust");
        assertLe(uDust, 4, "minting dust is at most a few wei");
    }

    // ===== 3. Views match actual payouts (mixed multi-market batches) =====

    struct V1 {
        uint256 m1;
        uint256 m2;
        uint256 m3;
        uint256 m4;
        uint32 pidP;
        uint32 pidB;
        uint256 num3;
        uint256 den3;
        uint32 pidC;
        uint256 num2;
        uint256 den2;
    }

    /// V1 Four unsettled markets (no promoter; buyer self-promotion plus creator as promoter; mixed; zero winners
    /// with a promoter) claimed in one batch: the preview, every Lens's preview, entitlementOf / claimBreakdown and
    /// referralItems match the actual claim field for field
    function test_multi_market_batches_preview_lens_and_actual_agree() public {
        V1 memory s;
        s.pidP = _reg(aPROMO);
        s.pidB = _reg(aBOB);
        _reg(aCAROL);
        s.pidC = _reg(aCRE);
        s.m1 = _mkt(aCRE, 3);
        s.m2 = _mkt(aCRE, 3);
        s.m3 = _mkt(aCRE, 3);
        s.m4 = _mkt(aCRE, 3);
        vm.warp(aT0 + 1 hours);
        _buy(aBOB, s.m1, 0, aX, address(0));
        _buy(aCAROL, s.m1, 1, aX, address(0));
        _buy(aBOB, s.m2, 0, aX, aBOB);
        _buy(aCAROL, s.m2, 1, aX, aCRE);
        _buy(aBOB, s.m3, 0, aX, aPROMO);
        _buy(aCAROL, s.m3, 1, aX, aCAROL);
        _buy(aDAVE, s.m3, 1, aX, address(0));
        _buy(aBOB, s.m4, 0, aX, aPROMO);
        _buy(aCAROL, s.m4, 1, aX, address(0));
        _report(s.m1, aCRE, 0);
        _report(s.m2, aCRE, 0);
        _report(s.m3, aCRE, 0);
        _report(s.m4, aCRE, 2);
        _toLocked(s.m4);
        _finalizeAll(s.m2, 3);
        _finalizeAll(s.m3, 3);
        _finalizeAll(s.m4, 3);
        s.num2 = _w(s.m2, aCAROL, 1, s.pidC);
        s.den2 = s.num2 + _w(s.m2, aBOB, 0, 0);
        _assertWeights(s.m2, s.num2, s.den2);
        s.num3 = _w(s.m3, aBOB, 0, s.pidP);
        s.den3 = s.num3 + _w(s.m3, aCAROL, 1, 0) + _w(s.m3, aDAVE, 1, 0);
        _v1Creator(s);
        _v1Promoter(s);
        _v1Trader(s);
    }

    function _ent(uint256 mid, address user) private view returns (Entitlement memory en) {
        en = E.st.entitlementOf(mid, user);
        for (uint256 k = 0; k < lensList.length; ++k) {
            assertEq(
                keccak256(abi.encode(lensList[k].claimBreakdown(mid, user))),
                keccak256(abi.encode(en)),
                "Lens.claimBreakdown = Settlement.entitlementOf"
            );
        }
    }

    function _v1Creator(V1 memory s) private {
        // Views before settlement (computed on the fly)
        Entitlement memory e1 = _ent(s.m1, aCRE);
        Entitlement memory e2 = _ent(s.m2, aCRE);
        Entitlement memory e3 = _ent(s.m3, aCRE);
        Entitlement memory e4 = _ent(s.m4, aCRE);
        assertEq(e1.creatorFee, 60e18, "m1 no promoter: 40%");
        assertEq(e2.creatorFee, 60e18 - _ce(15e18, s.num2, s.den2), "m2 creator as promoter: 40% - ceil(10% x ratio)");
        assertEq(e2.creatorUnrig, 1_000e18 - _ce(250e18, s.num2, s.den2), "m2 creator as promoter: minting");
        assertEq(e3.creatorFee, 120e18 - _ce(30e18, s.num3, s.den3), "m3 mixed: 40% - ceil(10% x ratio)");
        assertEq(e3.creatorUnrig, 2_000e18 - _ce(500e18, s.num3, s.den3), "m3 mixed: minting");
        assertEq(e4.creatorFee, 120e18 - 15e18, "m4 zero winners, ratio 1/2: 6% - 0.75%");
        ClaimItem[] memory items = new ClaimItem[](8);
        items[0] = ClaimItem(uint8(ItemKind.CREATOR_FEE), s.m1, 0, 0);
        items[1] = ClaimItem(uint8(ItemKind.CREATOR_FEE), s.m2, 0, 0);
        items[2] = ClaimItem(uint8(ItemKind.CREATOR_BOND), s.m1, 0, 0);
        items[3] = ClaimItem(uint8(ItemKind.CREATOR_FEE), s.m3, 0, 0);
        items[4] = ClaimItem(uint8(ItemKind.CREATOR_FEE), s.m4, 0, 0);
        items[5] = ClaimItem(uint8(ItemKind.CREATOR_BOND), s.m2, 0, 0);
        items[6] = ClaimItem(uint8(ItemKind.CREATOR_BOND), s.m3, 0, 0);
        items[7] = ClaimItem(uint8(ItemKind.CREATOR_BOND), s.m4, 0, 0);
        Receipt memory rc = _claim(aCRE, items);
        assertEq(
            rc.stableTotal,
            e1.creatorFee + e2.creatorFee + e3.creatorFee + e4.creatorFee + 400e18,
            "creator claim = sum of views + four bonds"
        );
        assertEq(rc.unrigTotal, e1.creatorUnrig + e2.creatorUnrig + e3.creatorUnrig, "creator minting = sum of views");
        // One minting share in each of three markets, each rounded down: the total is within 3 wei of the whole
        assertApproxAbs(rc.earlyTotal, rc.unrigTotal * 625 / 100, 3, "Early Rewards follow the minting claimed");
        // Views do not change after settlement and claim (they ignore the claimed bits)
        assertEq(_ent(s.m3, aCRE).creatorFee, e3.creatorFee, "view unchanged after claim");
        assertEq(_ent(s.m3, aCRE).claimedBits & 4, 4, "claimed bit set");
    }

    function _refItems(uint256 mid, address promoter) private view returns (ReferralItem[] memory ri) {
        (ri,) = E.st.referralItems(mid, promoter, 0, 3);
        for (uint256 k = 0; k < lensList.length; ++k) {
            (ReferralItem[] memory li,) = lensList[k].referralItems(mid, promoter, 0, 3);
            assertEq(keccak256(abi.encode(li)), keccak256(abi.encode(ri)), "Lens.referralItems = Settlement");
        }
    }

    function _v1Promoter(V1 memory s) private {
        ReferralItem[] memory r3 = _refItems(s.m3, aPROMO);
        ReferralItem[] memory r4 = _refItems(s.m4, aPROMO);
        assertEq(r3[0].fee, _fl(30e18, s.num3, s.den3), "m3 promoter view");
        assertEq(r3[0].unrig, _fl(500e18, s.num3, s.den3), "m3 promoter minting view");
        assertEq(r3[1].fee + r3[2].fee, 0, "m3 other options are 0");
        assertEq(r4[0].fee, 15e18, "m4 zero winners, ratio 1/2: 1.5% x 1/2");
        // Both self-promoting buyers show 0 in the views
        ReferralItem[] memory rb = _refItems(s.m2, aBOB);
        ReferralItem[] memory rcar = _refItems(s.m3, aCAROL);
        for (uint256 i = 0; i < 3; ++i) {
            assertEq(rb[i].fee + rb[i].unrig + rcar[i].fee + rcar[i].unrig, 0, "buyer self-promotion: view is 0");
        }
        _v1CreatorAsPromoter(s);
        ClaimItem[] memory items = new ClaimItem[](4);
        items[0] = ClaimItem(uint8(ItemKind.REFERRAL), s.m3, 0, 0);
        items[1] = ClaimItem(uint8(ItemKind.REFERRAL), s.m4, 0, 0);
        items[2] = ClaimItem(uint8(ItemKind.REFERRAL), s.m3, 1, 0);
        items[3] = ClaimItem(uint8(ItemKind.REFERRAL), s.m4, 1, 0);
        Receipt memory rc = _claim(aPROMO, items);
        assertEq(rc.stableTotal, r3[0].fee + r4[0].fee, "promoter claim = sum of views");
        assertEq(rc.unrigTotal, r3[0].unrig, "promoter minting = view");
        assertTrue(_refItems(s.m3, aPROMO)[0].claimed, "claimed bit set");
    }

    /// m2's creator as promoter: views as usual, claim = view; together with the creator share it equals the
    /// no-promoter full share, off by 0 or 1 wei
    function _v1CreatorAsPromoter(V1 memory s) private {
        ReferralItem[] memory rcre = _refItems(s.m2, aCRE);
        assertEq(rcre[1].fee, _fl(15e18, s.num2, s.den2), "m2 creator-as-promoter view");
        assertEq(rcre[1].unrig, _fl(250e18, s.num2, s.den2), "m2 creator-as-promoter minting view");
        assertEq(rcre[0].fee + rcre[0].unrig + rcre[2].fee + rcre[2].unrig, 0, "m2 other options are 0");
        Receipt memory rc = _claim1(aCRE, ItemKind.REFERRAL, s.m2, 1, 0);
        assertEq(rc.stableTotal, rcre[1].fee, "creator referral claim = view");
        assertEq(rc.unrigTotal, rcre[1].unrig, "creator referral minting claim = view");
        assertTrue(_refItems(s.m2, aCRE)[1].claimed, "claimed bit set");
        Entitlement memory e2 = _ent(s.m2, aCRE);
        assertApproxAbs(e2.creatorFee + rc.stableTotal, 60e18, 1, "m2 both shares = full 40%");
        assertApproxAbs(e2.creatorUnrig + rc.unrigTotal, 1_000e18, 1, "m2 minting total = full 10%");
    }

    function _v1Trader(V1 memory s) private {
        Entitlement memory e1 = _ent(s.m1, aBOB);
        Entitlement memory e2 = _ent(s.m2, aBOB);
        assertEq(e1.principalPart + e1.profitPart, 1_850e18, "m1 BOB view");
        assertEq(e2.principalPart + e2.profitPart, 1_850e18, "m2 BOB (self-promotion) view: position under pid=0");
        ClaimItem[] memory items = new ClaimItem[](5);
        items[0] = ClaimItem(uint8(ItemKind.POSITION), s.m1, 0, 0);
        items[1] = ClaimItem(uint8(ItemKind.POSITION), s.m2, 0, 0);
        items[2] = ClaimItem(uint8(ItemKind.POSITION), s.m2, 0, s.pidB);
        items[3] = ClaimItem(uint8(ItemKind.POSITION), s.m3, 0, s.pidP);
        items[4] = ClaimItem(uint8(ItemKind.POSITION), s.m4, 0, s.pidP);
        (uint256 st2) = _status(aBOB, ItemKind.POSITION, s.m2, 0, s.pidB);
        assertEq(st2, NOTHING_, "m2 pid=BOB key: nothing owed");
        Receipt memory rc = _claim(aBOB, items);
        // m3: gross pool 3000, BOB is the only winner: principal 1000 + profit 2000 - 300
        assertEq(rc.stableTotal, 1_850e18 + 1_850e18 + 2_700e18, "BOB total over three markets");
        assertEq(rc.unrigTotal, 7_000e18 + 7_000e18 + 14_000e18, "BOB minting total");
    }

    // ===== 4. Conservation (differential check against a model, fuzzable) =====

    struct Buy {
        address who;
        uint8 opt;
        uint256 amt; // principal still held at settlement
        uint8 via; // 0: none, unregistered or self; VIA_P: via aPROMO; VIA_C: via creator aCRE (real promoter)
        uint256 pen; // total penalty paid on exits from this position
        uint256 fr; // total weight frozen on exits from this position
    }

    uint8 internal constant VIA_P = 1;
    uint8 internal constant VIA_C = 2;

    struct Mdl {
        uint256 gross;
        uint256 wP;
        uint256 gw;
        uint256 num;
        uint256 den;
        uint256 paid;
        uint256 paidU;
        uint256 eIn;
        uint256 uIn;
        bool anyReal;
        uint32 pidP;
        uint32 pidC;
    }

    function _pidOf(uint8 via, uint32 pidP, uint32 pidC) private pure returns (uint32) {
        return via == VIA_P ? pidP : via == VIA_C ? pidC : 0;
    }

    /// After the buys: report, lock, finalize, settle; check every party against the model and check conservation
    function _runModel(uint256 mid, Buy[] memory bs, uint8 result) internal {
        Mdl memory d;
        d.pidP = E.admin.promoterId(aPROMO);
        d.pidC = E.admin.promoterId(aCRE);
        _report(mid, aCRE, result);
        _toLocked(mid);
        _finalizeAll(mid, 3);
        for (uint256 k = 0; k < bs.length; ++k) {
            uint256 w = _w(mid, bs[k].who, bs[k].opt, _pidOf(bs[k].via, d.pidP, d.pidC));
            d.gross += bs[k].amt + bs[k].pen;
            d.den += w + bs[k].fr;
            if (bs[k].via != 0) {
                d.num += w + bs[k].fr;
                d.anyReal = true;
            }
            if (bs[k].opt == result) {
                d.wP += bs[k].amt;
                d.gw += w;
            }
        }
        _assertWeights(mid, d.num, d.den);
        assertTrue(_hasPromoRaw(mid) == d.anyReal, "hasPromo iff there is a real promoter");
        Exp memory x;
        Mode mode = Mode.OPTION;
        if (d.wP == 0) {
            x = _expZeroWinner(d.gross);
            mode = Mode.ZERO_WINNER;
        } else if (d.gw == 0) {
            x = _expGwZero(d.gross, d.wP);
        } else {
            x = _expOption(d.gross, d.wP, _mktView(mid).reserved - _optView(mid, result).bucket);
        }
        Flow memory f = _settle(mid);
        _assertFlow(f, x);
        _assertRecord(mid, x, mode, d.wP == 0 ? 0 : d.gw);
        d.paid = f.stake + f.treStable;
        d.paidU = f.treUnrig + f.teamUnrig;
        d.eIn = E.m.claimInputs(mid, address(0), uint8(InputKind.CREATOR), 0, 0).earlyIn;
        d.uIn = x.uB + x.uC;
        _mdlCreatorAndPromoter(mid, bs, x, d);
        _mdlTraders(mid, bs, result, x, d);
        assertEq(_claimIfOwed(aCRE, ItemKind.CREATOR_BOND, mid, 0, 0).stableTotal, 100e18, "creator bond");
        // Conservation
        assertEq(d.paid + _bal(E.stable, address(E.m)), d.gross, "all payouts + pool balance = gross pool");
        assertLe(_bal(E.stable, address(E.m)), 12, "only rounding dust left in the pool");
        assertEq(d.paidU + _bal(E.unrig, address(E.m)), f.minted, "minting shares + dust = amount minted");
        assertLe(_bal(E.unrig, address(E.m)), 12, "only rounding dust left of minting");
    }

    function _early(Receipt memory rc, Mdl memory d) private pure {
        if (d.uIn == 0) {
            assertEq(rc.earlyTotal, 0, "no minting, no Early Rewards");
        } else {
            assertEq(
                rc.earlyTotal, rc.unrigTotal * d.eIn / d.uIn, "Early Rewards = minting claimed x earlyIn / unrigIn"
            );
        }
    }

    function _mdlCreatorAndPromoter(uint256 mid, Buy[] memory bs, Exp memory x, Mdl memory d) private {
        uint256 rf;
        uint256 ru;
        if (d.anyReal && d.den != 0) {
            rf = _ce(x.Hf, d.num, d.den);
            ru = _ce(x.Hu, d.num, d.den);
        }
        Receipt memory rc = _claimIfOwed(aCRE, ItemKind.CREATOR_FEE, mid, 0, 0);
        assertEq(rc.stableTotal, x.cF - rf, "creator fee = 40% - ceil(10% x ratio)");
        assertEq(rc.unrigTotal, x.uC - ru, "creator minting = 10% - ceil(2.5% x ratio)");
        _early(rc, d);
        d.paid += rc.stableTotal;
        d.paidU += rc.unrigTotal;
        uint256 pSum;
        uint256 pSumU;
        for (uint8 o = 0; o < 3; ++o) {
            for (uint8 v = VIA_P; v <= VIA_C; ++v) {
                if (v == VIA_C && d.pidC == 0) continue; // creator not registered: not a promoter
                rc = _mdlReferral(mid, bs, x, d, o, v);
                pSum += rc.stableTotal;
                pSumU += rc.unrigTotal;
            }
        }
        assertLe(pSum, rf, "promoters' total not above what the creator gives up");
        assertLe(pSumU, ru, "promoters' minting not above what the creator gives up");
        assertLe(pSum, x.Hf, "promoters' total not above 10% of protocol fee");
        d.paid += pSum;
        d.paidU += pSumU;
    }

    /// Promoter v (VIA_P = aPROMO, VIA_C = creator) claims its referral share on option o; checked against the model
    function _mdlReferral(uint256 mid, Buy[] memory bs, Exp memory x, Mdl memory d, uint8 o, uint8 v)
        private
        returns (Receipt memory rc)
    {
        uint256 wr;
        uint32 pid = _pidOf(v, d.pidP, d.pidC);
        for (uint256 k = 0; k < bs.length; ++k) {
            if (bs[k].via == v && bs[k].opt == o) wr += _w(mid, bs[k].who, o, pid) + bs[k].fr;
        }
        rc = _claimIfOwed(v == VIA_P ? aPROMO : aCRE, ItemKind.REFERRAL, mid, o, 0);
        assertEq(
            rc.stableTotal,
            d.den == 0 ? 0 : _fl(x.Hf, wr, d.den),
            "promoter = floor(10% x option weight / market weight)"
        );
        assertEq(rc.unrigTotal, d.den == 0 ? 0 : _fl(x.Hu, wr, d.den), "promoter minting = floor(2.5% x ratio)");
        _early(rc, d);
    }

    function _mdlTraders(uint256 mid, Buy[] memory bs, uint8 result, Exp memory x, Mdl memory d) private {
        for (uint256 k = 0; k < bs.length; ++k) {
            uint32 pid = _pidOf(bs[k].via, d.pidP, d.pidC);
            Receipt memory rc = _claimIfOwed(bs[k].who, ItemKind.POSITION, mid, 0, pid);
            uint256 es;
            uint256 eu;
            if (bs[k].opt == result) {
                es = bs[k].amt;
                if (d.gw != 0) {
                    es += _fl(_w(mid, bs[k].who, bs[k].opt, pid), x.D, d.gw);
                    eu = _fl(_w(mid, bs[k].who, bs[k].opt, pid), x.uB, d.gw);
                }
            }
            assertEq(rc.stableTotal, es, "trader = principal + floor(profit)");
            assertEq(rc.unrigTotal, eu, "trader minting = floor(70% x weight share)");
            _early(rc, d);
            d.paid += rc.stableTotal;
            d.paidU += rc.unrigTotal;
        }
    }

    /// Exit phase of the fuzz tests: the seed decides whether each buyer exits part (or all) of the position; the
    /// penalty and frozen weight are recorded in the model
    function _fuzzExits(uint256 mid, Buy[] memory bs, uint256 seed, uint256 t) private {
        uint32 pidP = E.admin.promoterId(aPROMO);
        uint32 pidC = E.admin.promoterId(aCRE);
        for (uint256 k = 0; k < bs.length; ++k) {
            seed = uint256(keccak256(abi.encode(seed, k, uint256(7))));
            if (seed % 2 == 0) continue;
            t += (seed >> 200) % 3 days;
            vm.warp(t);
            uint256 h = (seed >> 8) % 4 == 0 ? bs[k].amt : bound(seed >> 16, 1, bs[k].amt);
            (uint256 cash, uint256 fr) = _exit(bs[k].who, mid, bs[k].opt, _pidOf(bs[k].via, pidP, pidC), h);
            bs[k].amt -= h;
            bs[k].pen += h - cash;
            bs[k].fr += fr;
        }
    }

    /// C1 Fuzz: three buyers, each with a random option, amount and promoter mode (none / self / creator / real
    /// promoter / unregistered), and a random result (possibly zero winners, possibly winner weight 0). Every party is
    /// checked against the model, and funds and minting conservation are checked. Naming the creator is real
    /// promotion: the creator is a second promoter and claims per option as a promoter
    function testFuzz_model_and_conservation(uint256 seed) public {
        _reg(aPROMO);
        _reg(aBOB);
        _reg(aCAROL);
        _reg(aDAVE);
        _reg(aCRE);
        uint256 mid = _mkt(aCRE, 3);
        Buy[] memory bs = new Buy[](3);
        address[3] memory who = [aBOB, aCAROL, aDAVE];
        uint256 t = aT0 + 1 hours;
        for (uint256 k = 0; k < 3; ++k) {
            seed = uint256(keccak256(abi.encode(seed, k)));
            t += (seed >> 200) % 5 days;
            vm.warp(t);
            uint256 mode = (seed >> 8) % 5;
            address promoter =
                mode == 0 ? address(0) : mode == 1 ? who[k] : mode == 2 ? aCRE : mode == 3 ? aPROMO : aUNREG;
            uint8 via = mode == 3 ? VIA_P : mode == 2 ? VIA_C : 0;
            bs[k] = Buy(who[k], uint8(seed % 3), bound(seed >> 16, 1, 1e27), via, 0, 0);
            address logged = _buy(who[k], mid, bs[k].opt, bs[k].amt, promoter);
            assertEq(logged, mode == 3 ? aPROMO : mode == 2 ? aCRE : address(0), "promoter in the event");
        }
        _fuzzExits(mid, bs, seed, t);
        _runModel(mid, bs, uint8((seed >> 64) % 3));
    }

    /// C2 Fuzz: as C1, but only the none / real promoter / unregistered modes (no self-promotion)
    function testFuzz_model_without_self_promo(uint256 seed) public {
        _reg(aPROMO);
        uint256 mid = _mkt(aCRE, 3);
        Buy[] memory bs = new Buy[](3);
        address[3] memory who = [aBOB, aCAROL, aDAVE];
        uint256 t = aT0 + 1 hours;
        for (uint256 k = 0; k < 3; ++k) {
            seed = uint256(keccak256(abi.encode(seed, k, uint256(2))));
            t += (seed >> 200) % 5 days;
            vm.warp(t);
            uint256 mode = (seed >> 8) % 3;
            address promoter = mode == 0 ? address(0) : mode == 1 ? aPROMO : aUNREG;
            bs[k] = Buy(who[k], uint8(seed % 3), bound(seed >> 16, 1, 1e27), mode == 1 ? VIA_P : 0, 0, 0);
            address logged = _buy(who[k], mid, bs[k].opt, bs[k].amt, promoter);
            assertEq(logged, mode == 1 ? aPROMO : address(0), "promoter in the event");
        }
        _fuzzExits(mid, bs, seed, t);
        _runModel(mid, bs, uint8((seed >> 64) % 3));
    }

    // ===== 5. Extreme values =====

    /// X1 Close to the per-market principal cap (2^124), fully promoted: settlement and claims neither overflow nor
    /// get stuck
    function test_near_principal_cap_no_overflow_no_stuck() public {
        _reg(aPROMO);
        uint256 mid = _mkt(aCRE, 3);
        uint256 a = (uint256(1) << 123) - 1;
        Buy[] memory bs = new Buy[](2);
        vm.warp(aT0 + 1 hours);
        bs[0] = Buy(aBOB, 0, a, VIA_P, 0, 0);
        bs[1] = Buy(aCAROL, 1, a, VIA_P, 0, 0);
        // The loser buys first: the whole global available quota is reserved in the losing bucket, so the amount minted
        // at settlement is the largest
        _buy(aCAROL, mid, 1, a, aPROMO);
        _buy(aBOB, mid, 0, a, aPROMO);
        _runModel(mid, bs, 0);
    }

    /// X1b Zero winners close to the cap: the protocol fee is taken on the gross pool
    function test_near_principal_cap_zero_winner() public {
        _reg(aPROMO);
        uint256 mid = _mkt(aCRE, 3);
        uint256 a = (uint256(1) << 123) - 1;
        Buy[] memory bs = new Buy[](2);
        vm.warp(aT0 + 1 hours);
        bs[0] = Buy(aBOB, 0, a, VIA_P, 0, 0);
        bs[1] = Buy(aCAROL, 1, a, 0, 0, 0);
        _buy(aBOB, mid, 0, a, aPROMO);
        _buy(aCAROL, mid, 1, a, address(0));
        _runModel(mid, bs, 2);
    }

    /// X2 Tiny amounts: when 10% of the protocol fee rounds to 0 or 1 wei, nothing underflows or reverts
    function test_tiny_amounts_no_underflow() public {
        _reg(aPROMO);
        uint256[4] memory loser = [uint256(1), 5, 67, 133];
        for (uint256 j = 0; j < 4; ++j) {
            uint256 snap = vm.snapshotState();
            uint256 mid = _mkt(aCRE, 3);
            Buy[] memory bs = new Buy[](2);
            vm.warp(aT0 + 1 hours);
            bs[0] = Buy(aBOB, 0, 1, VIA_P, 0, 0);
            bs[1] = Buy(aCAROL, 1, loser[j], VIA_P, 0, 0);
            _buy(aBOB, mid, 0, 1, aPROMO);
            _buy(aCAROL, mid, 1, loser[j], aPROMO);
            _runModel(mid, bs, 0);
            vm.revertToState(snap);
        }
    }

    // ===== 6. Fingerprint: state and events of buys / exits without self-promotion =====

    /// After a fixed sequence (no promoter, unregistered, real promoter; two partial exits), hash the relevant
    /// Markets slots and the BoughtIn / Exit events and log both. Both layouts must give the same pair.
    function test_fingerprint_of_non_self_promo_sequence() public {
        (bytes32 st, bytes32 ev) = _fingerprint();
        log("FP_STATE", uint256(st));
        log("FP_EVENTS", uint256(ev));
        // Pinned values, the same on both layouts: the self-promotion rule must not change the state or events of a
        // sequence that involves no self-promotion
        assertEq(st, FP_STATE, "state fingerprint matches the pinned value");
        assertEq(ev, FP_EVENTS, "event fingerprint matches the pinned value");
    }

    bytes32 internal constant FP_STATE = 0x44daaf176a7f181b5e54b5e543780972f7d331abc3bb08c6c91bdc638f435eb2;
    bytes32 internal constant FP_EVENTS = 0xcb4a0e22c1aed681e5914483882d8fcd91553725fb873926e586669bc4395c9b;

    function _fingerprint() internal returns (bytes32 st, bytes32 ev) {
        uint32 pidP = _reg(aPROMO);
        uint256 mid = _mkt(aCRE, 3);
        vm.warp(aT0 + 1 hours);
        _buy(aBOB, mid, 0, aX, address(0));
        _buy(aCAROL, mid, 1, 2 * aX, aUNREG);
        vm.warp(aT0 + 2 hours);
        _buy(aDAVE, mid, 1, aX, aPROMO);
        _buy(aERIN, mid, 2, aX / 3, aPROMO);
        vm.warp(aT0 + 3 days);
        _exit(aDAVE, mid, 1, pidP, aX / 2);
        _exit(aBOB, mid, 0, 0, aX / 5);
        vm.warp(aT0 + 4 days);
        _buy(aBOB, mid, 0, 7e18, aPROMO);
        ev = evAcc;
        st = keccak256(abi.encode(_sl(0)));
        st = _mix(st, _mktSlot(mid), 12);
        for (uint8 i = 0; i < 3; ++i) {
            st = _mix(st, _optSlot(mid, i), 5);
            st = _mix(st, _promoSlot(mid, i, pidP), 3);
        }
        st = _mix(st, _posSlot(mid, aBOB, 0, 0), 2);
        st = _mix(st, _posSlot(mid, aBOB, 0, pidP), 2);
        st = _mix(st, _posSlot(mid, aCAROL, 1, 0), 2);
        st = _mix(st, _posSlot(mid, aDAVE, 1, pidP), 2);
        st = _mix(st, _posSlot(mid, aDAVE, 1, 0), 2);
        st = _mix(st, _posSlot(mid, aERIN, 2, pidP), 2);
        st = _mix(st, _umSlot(mid, aBOB), 1);
        st = _mix(st, _umSlot(mid, aCAROL), 1);
        st = _mix(st, _umSlot(mid, aDAVE), 1);
        st = _mix(st, _umSlot(mid, aERIN), 1);
    }

    function _mix(bytes32 acc, uint256 base, uint256 n) private view returns (bytes32) {
        for (uint256 i = 0; i < n; ++i) {
            acc = keccak256(abi.encode(acc, _sl(base + i)));
        }
        return acc;
    }
}

/// Single-contract layout: `src/Markets.sol` (legacy) + LensMarkets + the unsplit Lens
contract SelfPromotionSingleContractTest is LensLive, SelfPromotionCases {
    Lens internal one;

    function _marketsHasViews() internal pure override returns (bool) {
        return true;
    }

    function _freshenFeed() internal override {
        feed.setRound(9, 3000e8, block.timestamp, block.timestamp, 9);
    }

    function _fundUsdc(address who, uint256 amount6) internal override {
        usdc.mint(who, amount6);
        vm.prank(who);
        usdc.approve(address(conv), type(uint256).max);
    }

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(aT0);
        deployLensOnLive();
        one = new Lens(
            Lens.LensArgs({
                token: address(unrig),
                admin: address(admin),
                markets: address(markets),
                factory: address(factory),
                settlement: address(settlement),
                claims: address(settlement),
                outcome: address(outcome),
                voting: address(voting),
                staking: address(staking),
                stakeLedger: address(staking),
                oracle: address(oracle),
                converter: address(conv),
                umaAdapter0: address(uma),
                lensMarkets: address(0),
                lensStake: address(0),
                minterIndex: 0
            })
        );
        E.m = IMarkets(address(markets));
        E.admin = admin;
        E.st = settlement;
        E.oc = outcome;
        E.fac = factory;
        E.stable = address(stable);
        E.conv = address(conv);
        E.unrig = address(unrig);
        E.treasury = TREASURY;
        E.team = TEAM;
        lensList.push(ILensMarkets(address(lensMkt)));
        lensList.push(ILensMarkets(address(one)));
        _commonSetup();
    }
}

/// Production layout: `MarketsSplit` deployed from its real creation code in `out-ir-chk/` (the other contracts
/// as in the deployment table)
contract SelfPromotionSplitLayoutTest is DeploySplit, SelfPromotionCases {
    function _marketsHasViews() internal pure override returns (bool) {
        return false;
    }

    function _freshenFeed() internal override {
        feed.setRound(9, 3000e8, block.timestamp, block.timestamp, 9);
    }

    function _fundUsdc(address who, uint256 amount6) internal override {
        usdc.mint(who, amount6);
        vm.prank(who);
        usdc.approve(address(conv), type(uint256).max);
    }

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(aT0);
        deployBatch();
        vm.prank(ADMIN_OWNER);
        admin.setNewMarketsStopped(false);
        E.m = IMarkets(marketsSplit);
        E.admin = admin;
        E.st = settlement;
        E.oc = outcome;
        E.fac = factory;
        E.stable = address(stable);
        E.conv = address(conv);
        E.unrig = address(unrig);
        E.treasury = TREASURY;
        E.team = TEAM;
        lensList.push(ILensMarkets(address(lensMkt)));
        _commonSetup();
    }

    /// The deployed MarketsSplit: runtime code matches the `out-ir-chk` artifact (immutables masked) and fits EIP-170
    function test_split_runtime_matches_artifact_and_fits_eip170() public view {
        assertTrue(codeMatches(marketsSplit, SPLIT_ARTIFACT), "runtime code = out-ir-chk artifact");
        log("MarketsSplit runtime bytes", marketsSplit.code.length);
        assertLe(marketsSplit.code.length, 24_576, "EIP-170");
    }
}
