// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {SelfPromotionScenarios} from "./SelfPromotionScenarios.sol";
import {LensLive} from "../../base/LensLive.sol";
import {DeploySplit} from "../../base/DeploySplit.sol";
import {Lens} from "../../../src/Lens.sol";
import {IMarkets} from "../../../src/interfaces/IMarkets.sol";
import {ILensMarkets} from "../../../src/interfaces/ILens.sol";
import {FixedPointMathLib} from "../../../src/lib/FixedPointMathLib.sol";
import {
    ClaimItem,
    ClaimInputs,
    Receipt,
    ItemKind,
    ItemStatus,
    InputKind,
    SettleRecord
} from "../../../src/interfaces/UnrigTypes.sol";

/// The creator can be the promoter of their own market.
///
/// In buyIn, a promoter who is the buyer is treated as no promoter; a promoter who is the market's creator is recorded
/// as usual. With the creator as promoter: BoughtIn records the creator, the position is keyed on pid = creator, the
/// referral record is kept and hasPromo is set. After settlement the creator claims under each identity separately:
/// CREATOR_FEE is recorded in slot 4 of claimed[mid][user], REFERRAL in refClaimed[mid][pid]; neither blocks the other
/// and nothing is paid twice.
///
/// Fixture F (G1–G4): 3 options; BOB buys 1000 of option 0 and CAROL 1000 of option 1, at the same moment, both naming
/// the creator as promoter; the creator reports option 0.
///   Profit 1000, protocol fee 150: cF = 60, Hf = 15; minted 10000: uC = 1000, Hu = 250. Both options have equal
///   promoter weight, so promoNum = promoDen.
///   Creator's share = cF − ⌈Hf⌉ = 45 and uC − ⌈Hu⌉ = 750 (30% of the protocol fee, 7.5% of minting); each of the two
///   referral items ⌊15/2⌋ = 7.5 and ⌊250/2⌋ = 125 (together 10% of the protocol fee, 2.5% of minting). The two
///   identities together get 60 and 1000, exactly what the creator gets without promoting.
/// Side effect: with a promoter on the market, the creator's share can be claimed only after every option that was
/// used is finalized (finalizedReady); the amount does not change.
abstract contract CreatorAsPromoterCases is SelfPromotionScenarios {
    uint256 internal constant PAID_ = uint256(uint8(ItemStatus.PAID));
    uint256 internal constant NOTHING_ = uint256(uint8(ItemStatus.NOTHING_OWED));
    uint256 internal constant NOT_READY_ = uint256(uint8(ItemStatus.NOT_READY));
    uint256 internal constant ALREADY_ = uint256(uint8(ItemStatus.ALREADY_CLAIMED));

    /// forge decodes this by its signature and prints it in the -vv log
    event log_named_uint(string key, uint256 val);

    function _fl(uint256 a, uint256 b, uint256 c) internal pure returns (uint256) {
        return FixedPointMathLib.fullMulDiv(a, b, c);
    }

    function _ce(uint256 a, uint256 b, uint256 c) internal pure returns (uint256) {
        return FixedPointMathLib.fullMulDivUp(a, b, c);
    }

    /// Fixture F: create the market, both buys name the creator as promoter, report option 0, lock; returns mid
    function _fixtureF() internal returns (uint256 mid, uint32 pidC) {
        uint256[] memory ms;
        (ms, pidC) = _fixtureFn(1);
        mid = ms[0];
    }

    /// n identical markets, created, bought into and reported at the same moments
    function _fixtureFn(uint256 n) internal returns (uint256[] memory ms, uint32 pidC) {
        pidC = _reg(aCRE);
        ms = new uint256[](n);
        for (uint256 j = 0; j < n; ++j) {
            ms[j] = _mkt(aCRE, 3);
        }
        vm.warp(aT0 + 1 hours);
        for (uint256 j = 0; j < n; ++j) {
            assertEq(_buy(aBOB, ms[j], 0, aX, aCRE), aCRE, "BoughtIn records the creator");
            assertEq(_buy(aCAROL, ms[j], 1, aX, aCRE), aCRE, "BoughtIn records the creator");
        }
        for (uint256 j = 0; j < n; ++j) {
            _report(ms[j], aCRE, 0);
        }
        for (uint256 j = 0; j < n; ++j) {
            _toLocked(ms[j]);
        }
    }

    function _items3(uint256 mid, ItemKind k0, uint256 a0, ItemKind k1, uint256 a1, ItemKind k2, uint256 a2)
        internal
        pure
        returns (ClaimItem[] memory items)
    {
        items = new ClaimItem[](3);
        items[0] = ClaimItem(uint8(k0), mid, a0, 0);
        items[1] = ClaimItem(uint8(k1), mid, a1, 0);
        items[2] = ClaimItem(uint8(k2), mid, a2, 0);
    }

    function _assertFee(Receipt memory rc) internal pure {
        assertEq(rc.stableTotal, 45e18, unicode"creator's share = 60 − 15 = 45 (30% of the protocol fee)");
        assertEq(rc.unrigTotal, 750e18, unicode"creator's share = 1000 − 250 = 750 (7.5% of minting)");
    }

    function _assertRef(Receipt memory rc) internal pure {
        assertEq(rc.stableTotal, 7.5e18, unicode"one referral item = ⌊15 / 2⌋ = 7.5");
        assertEq(rc.unrigTotal, 125e18, unicode"one referral item = ⌊250 / 2⌋ = 125");
    }

    /// Claiming the same item again: the preview says ALREADY_CLAIMED and the claim reverts with NothingToClaim
    function _assertNoSecond(ItemKind k, uint256 mid, uint256 a) internal {
        assertEq(_status(aCRE, k, mid, a, 0), ALREADY_, "already claimed: preview ALREADY_CLAIMED");
        _claimReverts(aCRE, _item(k, mid, a, 0), SEL_NOTHING, "already claimed: a second claim reverts");
    }

    // ===== G1: recorded as a promoter; with a promoter, claims wait for finalize; fee first, then referral =====

    function test_creator_as_promoter_is_recorded_and_fee_first_then_referral() public {
        (uint256 mid, uint32 pidC) = _fixtureF();
        // bookkeeping: the position is on the pid = creator key, the referral record is kept, hasPromo is set
        assertEq(_posView(mid, aBOB, 0, pidC).P, aX, "BOB's position is on the pid = creator key");
        assertEq(_posView(mid, aBOB, 0, 0).P, 0, "nothing on the pid = 0 key");
        assertEq(_promoOpt(mid, aCRE, 0).Wr, aX, "creator's referral record on option 0: Wr = 1000");
        assertEq(_promoOpt(mid, aCRE, 1).Wr, aX, "creator's referral record on option 1: Wr = 1000");
        assertTrue(_hasPromoRaw(mid), "raw slot: hasPromo set");
        assertTrue(_hasPromoView(mid), "claimInputs: hasPromo set");
        // before finalize, both the creator's share and the referral are NOT_READY; a claim reverts with
        // ItemNotClaimable
        assertEq(
            _status(aCRE, ItemKind.CREATOR_FEE, mid, 0, 0), NOT_READY_, "creator's share NOT_READY before finalize"
        );
        assertEq(_status(aCRE, ItemKind.REFERRAL, mid, 0, 0), NOT_READY_, "referral NOT_READY before finalize");
        _claimReverts(
            aCRE,
            _item(ItemKind.CREATOR_FEE, mid, 0, 0),
            SEL_NOT_CLAIMABLE,
            "claiming the creator's share before finalize reverts"
        );
        _finalizeAll(mid, 3);
        uint256 wAll = _w(mid, aBOB, 0, pidC) + _w(mid, aCAROL, 1, pidC);
        _assertWeights(mid, wAll, wAll);
        // fee first
        _assertFee(_claim1(aCRE, ItemKind.CREATOR_FEE, mid, 0, 0));
        _assertNoSecond(ItemKind.CREATOR_FEE, mid, 0);
        // the two referral items are not blocked
        assertEq(_status(aCRE, ItemKind.REFERRAL, mid, 0, 0), PAID_, "option 0 referral still claimable after the fee");
        assertEq(_status(aCRE, ItemKind.REFERRAL, mid, 1, 0), PAID_, "option 1 referral still claimable after the fee");
        _assertRef(_claim1(aCRE, ItemKind.REFERRAL, mid, 0, 0));
        _assertRef(_claim1(aCRE, ItemKind.REFERRAL, mid, 1, 0));
        _assertNoSecond(ItemKind.REFERRAL, mid, 0);
        _assertNoSecond(ItemKind.REFERRAL, mid, 1);
        _assertNoSecond(ItemKind.CREATOR_FEE, mid, 0);
        assertEq(_status(aCRE, ItemKind.REFERRAL, mid, 2, 0), NOTHING_, "option 2, nobody bought: no referral owed");
    }

    // ===== G2: referral first, then fee =====

    function test_referral_first_then_fee() public {
        (uint256 mid,) = _fixtureF();
        _finalizeAll(mid, 3);
        _assertRef(_claim1(aCRE, ItemKind.REFERRAL, mid, 1, 0));
        _assertNoSecond(ItemKind.REFERRAL, mid, 1);
        assertEq(
            _status(aCRE, ItemKind.CREATOR_FEE, mid, 0, 0), PAID_, "creator's share still claimable after the referral"
        );
        _assertRef(_claim1(aCRE, ItemKind.REFERRAL, mid, 0, 0));
        _assertFee(_claim1(aCRE, ItemKind.CREATOR_FEE, mid, 0, 0));
        _assertNoSecond(ItemKind.CREATOR_FEE, mid, 0);
        _assertNoSecond(ItemKind.REFERRAL, mid, 0);
        _assertNoSecond(ItemKind.REFERRAL, mid, 1);
    }

    // ===== G3: both identities claimed in one transaction =====

    function test_both_identities_in_one_claim() public {
        (uint256[] memory ms,) = _fixtureFn(2);
        uint256 mid = ms[0];
        uint256 mid2 = ms[1];
        _finalizeAll(mid, 3);
        _finalizeAll(mid2, 3);
        Receipt memory rc =
            _claim(aCRE, _items3(mid, ItemKind.REFERRAL, 0, ItemKind.CREATOR_FEE, 0, ItemKind.REFERRAL, 1));
        assertEq(rc.stableTotal, 60e18, "total 45 + 7.5 + 7.5 = 60 = cF without promoting");
        assertEq(rc.unrigTotal, 1_000e18, "total 750 + 125 + 125 = 1000 = uC without promoting");
        _assertNoSecond(ItemKind.CREATOR_FEE, mid, 0);
        _assertNoSecond(ItemKind.REFERRAL, mid, 0);
        _assertNoSecond(ItemKind.REFERRAL, mid, 1);
        // the same item twice in one claim: the second is not paid
        ClaimItem[] memory dup = _items3(mid2, ItemKind.CREATOR_FEE, 0, ItemKind.CREATOR_FEE, 0, ItemKind.REFERRAL, 0);
        rc = _claim(aCRE, dup);
        assertEq(rc.stableTotal, 45e18 + 7.5e18, "duplicate CREATOR_FEE paid once");
        assertEq(rc.unrigTotal, 750e18 + 125e18, "duplicate CREATOR_FEE paid once (minting)");
    }

    // ===== G4: claim under one identity only: the other stays owed, same amount =====

    function test_claim_only_one_identity() public {
        (uint256[] memory ms,) = _fixtureFn(2);
        uint256 mA = ms[0];
        uint256 mB = ms[1];
        _finalizeAll(mA, 3);
        _finalizeAll(mB, 3);
        // market A: fee only
        _assertFee(_claim1(aCRE, ItemKind.CREATOR_FEE, mA, 0, 0));
        (, Receipt memory p0,) = E.st.previewClaim(aCRE, _item(ItemKind.REFERRAL, mA, 0, 0), _po());
        assertEq(p0.stableTotal, 7.5e18, "fee only: referral on option 0 still owes 7.5");
        assertEq(p0.unrigTotal, 125e18, "fee only: referral on option 0 still owes 125");
        // market B: referral only
        _assertRef(_claim1(aCRE, ItemKind.REFERRAL, mB, 0, 0));
        _assertRef(_claim1(aCRE, ItemKind.REFERRAL, mB, 1, 0));
        (, Receipt memory pf,) = E.st.previewClaim(aCRE, _item(ItemKind.CREATOR_FEE, mB, 0, 0), _po());
        assertEq(pf.stableTotal, 45e18, "referral only: creator's share still owes 45");
        assertEq(pf.unrigTotal, 750e18, "referral only: creator's share still owes 750");
        // claiming in one market does not affect the other
        assertEq(_status(aCRE, ItemKind.REFERRAL, mA, 1, 0), PAID_, "market A: referral on option 1 still claimable");
        assertEq(_status(aCRE, ItemKind.CREATOR_FEE, mB, 0, 0), PAID_, "market B: creator's share still claimable");
    }

    // ===== G5 conservation: after all claims, what is left differs from the non-promoting case only by dust =====

    /// Two markets M and K with the same four buys at the same moments, both reporting option 0; only BOB's and DAVE's
    /// buys differ: in M they name the creator, in K no promoter. CAROL goes through PROMO (a real promoter) in both;
    /// ERIN names no promoter in both.
    /// Amounts are deliberately uneven (1000, 700, 333.33…, 250) and the moments staggered, so no weight divides
    /// evenly.
    /// Both markets have the same total fund pool, amount minted, PROMO promoter weight and market-wide denominator
    /// promoDen; only the creator's take differs:
    ///   K: cF − ⌈Hf·wP/den⌉; M: cF − ⌈Hf·(wP + wB + wD)/den⌉ + ⌊Hf·wB/den⌋ + ⌊Hf·wD/den⌋ (likewise for $UNRIG
    ///   with uC, Hu).
    /// So M pays out less (= leaves more in the contract) by d = ⌈p + b + q⌉ − ⌈p⌉ − ⌊b⌋ − ⌊q⌋, 0 ≤ d ≤ 2 wei (each of
    /// the two referral items loses < 1, and ⌈⌉ deducts at most 1 more).
    /// The test computes d from the weights it reads, asserts the contract keeps exactly d more, and asserts 0 ≤ d ≤ 2.
    struct G5 {
        uint256 m;
        uint256 k;
        uint32 pidC;
        uint32 pidP;
        uint256 outMs;
        uint256 outMu;
        uint256 outKs;
        uint256 outKu;
        uint256 earlyM;
        uint256 earlyK;
    }

    function test_conservation_against_creator_not_promoting() public {
        G5 memory s;
        s.pidC = _reg(aCRE);
        s.pidP = _reg(aPROMO);
        s.m = _mkt(aCRE, 3);
        s.k = _mkt(aCRE, 3);
        uint256 third = uint256(1_000e18) / 3;
        vm.warp(aT0 + 1 hours);
        _buy(aBOB, s.m, 0, aX, aCRE);
        _buy(aBOB, s.k, 0, aX, address(0));
        vm.warp(aT0 + 3 hours + 17);
        _buy(aCAROL, s.m, 1, 700e18, aPROMO);
        _buy(aCAROL, s.k, 1, 700e18, aPROMO);
        vm.warp(aT0 + 7 days + 1234);
        _buy(aDAVE, s.m, 2, third, aCRE);
        _buy(aDAVE, s.k, 2, third, address(0));
        vm.warp(aT0 + 19 days + 5);
        _buy(aERIN, s.m, 0, 250e18, address(0));
        _buy(aERIN, s.k, 0, 250e18, address(0));
        _report(s.m, aCRE, 0);
        _report(s.k, aCRE, 0);
        _toLocked(s.m);
        _toLocked(s.k);
        _finalizeAll(s.m, 3);
        _finalizeAll(s.k, 3);
        E.st.settle(s.m);
        E.st.settle(s.k);
        // precondition: same denominator and same PROMO weight in both markets
        assertEq(_wView(s.m).promoDen, _wView(s.k).promoDen, "precondition: same promoDen in both");
        assertEq(_promoOpt(s.m, aPROMO, 1).weight, _promoOpt(s.k, aPROMO, 1).weight, "precondition: same PROMO weight");
        (s.outMs, s.outMu, s.earlyM) = _drain(s.m, s.pidC, s.pidP, true);
        (s.outKs, s.outKu, s.earlyK) = _drain(s.k, s.pidC, s.pidP, false);
        _g5Check(s);
    }

    function _g5Check(G5 memory s) private {
        uint256 den = _wView(s.m).promoDen;
        uint256 p = _promoOpt(s.m, aPROMO, 1).weight;
        uint256 b = _promoOpt(s.m, aCRE, 0).weight;
        uint256 q = _promoOpt(s.m, aCRE, 2).weight;
        assertEq(_wView(s.m).promoNum, p + b + q, "M: numerator = PROMO + the creator's two items");
        assertEq(_wView(s.k).promoNum, p, "K: numerator is PROMO only");
        assertTrue(b > 0 && q > 0, "precondition: both of the creator's promoter weights are > 0");
        (uint256 Hf, uint256 Hu) = _hfHu(s.m);
        uint256 dS = _ce(Hf, p + b + q, den) - _ce(Hf, p, den) - _fl(Hf, b, den) - _fl(Hf, q, den);
        uint256 dU = _ce(Hu, p + b + q, den) - _ce(Hu, p, den) - _fl(Hu, b, den) - _fl(Hu, q, den);
        emit log_named_uint("G5 stable: K paid out", s.outKs);
        emit log_named_uint("G5 stable: M paid out", s.outMs);
        emit log_named_uint("G5 stable: d (wei left in M beyond K)", dS);
        emit log_named_uint("G5 unrig: d (wei left in M beyond K)", dU);
        emit log_named_uint("G5 early: K credited", s.earlyK);
        emit log_named_uint("G5 early: M credited", s.earlyM);
        assertEq(s.outKs - s.outMs, dS, "stablecoin M keeps beyond K = d (computed from the weights)");
        assertEq(s.outKu - s.outMu, dU, "$UNRIG M keeps beyond K = d");
        // d ≤ 2 holds only for this fixture: 2 options carry creator promoter weight (0 and 2). In general the bound
        // is the number of such options, at most 1 wei each (the creator's deduction rounds up once, the referral
        // side rounds down once per option)
        assertLe(dS, 2, unicode"stablecoin dust ≤ 2 wei (this fixture: 2 options with creator promoter weight)");
        assertLe(dU, 2, unicode"$UNRIG dust ≤ 2 wei (same)");
        // Early Rewards: in each market the total credited does not exceed the market's earlyIn; M gets no more
        // minting than K, and no more Early Rewards than K
        assertLe(s.earlyM, _earlyIn(s.m), unicode"M: total Early Rewards ≤ earlyIn");
        assertLe(s.earlyK, _earlyIn(s.k), unicode"K: total Early Rewards ≤ earlyIn");
        assertLe(s.earlyM, s.earlyK, "M is credited no more Early Rewards than K");
    }

    function _hfHu(uint256 mid) private view returns (uint256 Hf, uint256 Hu) {
        ClaimInputs memory c = E.m.claimInputs(mid, aCRE, uint8(InputKind.CREATOR), 0, 0);
        assertTrue(c.hasPromo, "precondition: hasPromo");
        (SettleRecord memory r, bool settled,) = E.st.record(mid);
        assertTrue(settled, "precondition: settled");
        (Hf, Hu) = (r.Hf, r.Hu);
    }

    function _earlyIn(uint256 mid) private view returns (uint256) {
        return E.m.claimInputs(mid, aCRE, uint8(InputKind.CREATOR), 0, 0).earlyIn;
    }

    /// Claims everything everyone can claim in one market; returns the stablecoin and $UNRIG paid out by Markets, and
    /// the total Early Rewards in the receipts
    function _drain(uint256 mid, uint32 pidC, uint32 pidP, bool creatorPromotes)
        private
        returns (uint256 outS, uint256 outU, uint256 early)
    {
        uint256 s0 = _bal(E.stable, address(E.m));
        uint256 u0 = _bal(E.unrig, address(E.m));
        uint32 pidBD = creatorPromotes ? pidC : 0;
        early += _claimIfOwed(aBOB, ItemKind.POSITION, mid, 0, pidBD).earlyTotal;
        early += _claimIfOwed(aERIN, ItemKind.POSITION, mid, 0, 0).earlyTotal;
        early += _claimIfOwed(aCAROL, ItemKind.POSITION, mid, 0, pidP).earlyTotal;
        early += _claimIfOwed(aDAVE, ItemKind.POSITION, mid, 0, pidBD).earlyTotal;
        for (uint256 i = 0; i < 3; ++i) {
            early += _claimIfOwed(aPROMO, ItemKind.REFERRAL, mid, i, 0).earlyTotal;
            early += _claimIfOwed(aCRE, ItemKind.REFERRAL, mid, i, 0).earlyTotal;
        }
        early += _claimIfOwed(aCRE, ItemKind.CREATOR_FEE, mid, 0, 0).earlyTotal;
        early += _claimIfOwed(aCRE, ItemKind.CREATOR_BOND, mid, 0, 0).earlyTotal;
        early += _claimIfOwed(aCRE, ItemKind.BOND, mid, 0, 0).earlyTotal;
        outS = s0 - _bal(E.stable, address(E.m));
        outU = u0 - _bal(E.unrig, address(E.m));
    }
}

/// Layout one: `src/Markets.sol` (legacy) + LensMarkets + the unsplit Lens
contract CreatorAsPromoterSingleContractTest is LensLive, CreatorAsPromoterCases {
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
        _fundU(aPROMO);
    }
}

/// Production layout: `MarketsSplit` really deployed from its creation code in `out-ir-chk/` (the other contracts as in
/// the deployment table)
contract CreatorAsPromoterSplitLayoutTest is DeploySplit, CreatorAsPromoterCases {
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
        _fundU(aPROMO);
    }
}
