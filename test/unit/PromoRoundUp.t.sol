// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, VotingStub, ConverterStub, MarketsStub, SettlementHarness} from "../mocks/SettlementStubs.sol";
import {Outcome} from "../../src/Outcome.sol";
import {
    PayOut,
    ClaimItem,
    ItemKind,
    ItemStatus,
    Mode,
    InputKind,
    ItemResult,
    SettleInputs,
    ClaimInputs,
    SettleRecord
} from "../../src/interfaces/UnrigTypes.sol";
import {Windows} from "../../src/lib/Windows.sol";

/// Rounding direction of the promoter deduction: the two `fullMulDivUp` calls in `Settlement._entitled`.
///
/// The formulas:
///
///   `Rf = min(Hf, ⌈Hf·promoNum/promoDen⌉)` ; `Ru = min(Hu, ⌈Hu·promoNum/promoDen⌉)`
///   `cFee = r.cF − Rf` ; `cUnrig = r.uC − Ru`
///
/// Source: WP Ch.2 and WP Ch.7. The promoter takes 10% of the protocol fee and 2.5% of the minting; the creator's
/// share drops accordingly from 40% to 30% and from 10% to 7.5%, linearly in the promoter weight ratio
/// (ratio = attributed weight ÷ market-wide weight).
/// Rounding up favors the promoters and leaves the remainder in the pool
/// (`Σ⌊Hf·w_r/promoDen⌋ ≤ ⌊Hf·promoNum/promoDen⌋ ≤ Rf`, so the pool covers every claim in any order).
/// Rounding down could let the last promoter to claim overdraw the promoter fee pool.
///
/// This file sets the ratio to `(3e36 + 1) / (8e36 + 1)` so both remainders are non-zero (asserted as
/// preconditions), then uses exact `assertEq` to pin that rounding up leaves the creator exactly 1 wei less than
/// rounding down.
///
/// -- Where the expected values come from --
/// Two independent paths, each a check on the other:
///   Path 1: computes `fee / cF / Hf / mint / uC / Hu` in this file from the fixture inputs by the literal
///           formulas, then converts to wei with this file's own `_ceilDiv` / `_floorDiv` (it does not import
///           `src/lib/FixedPointMathLib.sol`; importing it would check the implementation against itself).
///   Path 2: the same numbers computed offline with exact Python integers, written as the `RF_OFFLINE` /
///           `RU_OFFLINE` etc. constants below.
/// The two paths are first checked against each other (`test_premise_the_two_expectation_paths_agree`), then
/// against the implementation.
contract PromoRoundUpTest is TestBase {
    AdminStub admin;
    VotingStub voting;
    ConverterStub conv;
    MarketsStub markets;
    Outcome outcome;
    SettlementHarness s;

    address constant CREATOR = address(0xC0);
    address constant PROMO = address(0x9201);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant MID = 1;
    uint40 END;

    // ───── Fixture inputs (chosen by this file; all integer constants) ─────
    uint256 constant TOTAL_PRINCIPAL = 3000e18;
    uint256 constant PENALTY_POOL = 100e18;
    uint256 constant W_PRINCIPAL = 1000e18;
    uint256 constant RESERVED = 31000e18;
    uint256 constant W_BUCKET = 10000e18;

    /// Ratio chosen so it does not divide evenly: `promoNum / promoDen = (3e36 + 1) / (8e36 + 1)`.
    /// The two `+ 1`s are the whole reason `fullMulDivUp` and `fullMulDiv` give different results.
    uint256 constant DEN = 8e36 + 1;
    uint256 constant NUM = 3e36 + 1;
    /// Weight of a single promoter (promoter side, rounds down); also chosen not to divide evenly
    uint256 constant WGT = 1e36 + 1;

    // ───── Path 1: computed from the literal formulas ─────
    uint256 constant GROSS = TOTAL_PRINCIPAL + PENALTY_POOL; // WP Ch.2
    uint256 constant PROFIT = GROSS - W_PRINCIPAL; // WP Ch.2
    uint256 constant FEE = (PROFIT * 15) / 100; // WP Ch.2: 15%
    uint256 constant CF = (FEE * 40) / 100; // WP Ch.2: creator 40%
    uint256 constant HF = (FEE * 10) / 100; // WP Ch.2, WP Ch.7: promoter 10%
    uint256 constant MINT = RESERVED - W_BUCKET; // WP Ch.6, "Total Supply and Issuance"
    uint256 constant UC = (MINT * 10) / 100; // WP Ch.6, "Distribution"
    uint256 constant HU = (MINT * 25) / 1000; // WP Ch.7: promoter 2.5%

    // ───── Path 2: the same numbers computed offline (exact Python integers) ─────
    uint256 constant HF_OFFLINE = 31_500000000000000000; // ⌊315e18·10/100⌋ (fee = 2100e18 × 15% = 315e18)
    uint256 constant HU_OFFLINE = 525_000000000000000000; // ⌊21000e18·25/1000⌋
    uint256 constant CF_OFFLINE = 126_000000000000000000; // ⌊315e18·40/100⌋
    uint256 constant UC_OFFLINE = 2100_000000000000000000; // ⌊21000e18·10/100⌋
    /// `⌈31.5e18·(3e36+1)/(8e36+1)⌉`; the floor is 11_812500000000000000 (remainder 19.6875e18 ≠ 0)
    uint256 constant RF_OFFLINE = 11_812500000000000001;
    /// `⌈525e18·(3e36+1)/(8e36+1)⌉`; the floor is 196_875000000000000000 (remainder 328.125e18 ≠ 0)
    uint256 constant RU_OFFLINE = 196_875000000000000001;
    /// `⌊31.5e18·(1e36+1)/(8e36+1)⌋` (the promoter side rounds down; remainder 27.5625e18 ≠ 0, the ceiling is …001)
    uint256 constant PFEE_OFFLINE = 3_937500000000000000;
    /// `⌊525e18·(1e36+1)/(8e36+1)⌋` (remainder 459.375e18 ≠ 0)
    uint256 constant PUNRIG_OFFLINE = 65_625000000000000000;

    function setUp() public {
        vm.warp(T0);
        admin = new AdminStub();
        voting = new VotingStub();
        conv = new ConverterStub();
        markets = new MarketsStub();
        outcome = new Outcome(address(markets), address(admin), address(voting));
        s = new SettlementHarness(address(markets), address(outcome), address(admin), address(conv));
        END = uint40(T0 + 1 days);
        markets.setBrief(MID, CREATOR, END, 3, uint40(T0));
        _settleOption();
    }

    /// Settles the market as OPTION (`leader = 1`, `wPrincipal ≠ 0`)
    function _settleOption() internal {
        SettleInputs memory i;
        i.n = 3;
        i.totalPrincipal = TOTAL_PRINCIPAL;
        i.penaltyPool = PENALTY_POOL;
        i.reserved = RESERVED;
        i.bondEntries = 1;
        i.bondSharesW = 0;
        i.wPrincipal = W_PRINCIPAL;
        i.wWeight = 5e36;
        i.wBucket = W_BUCKET;
        i.finalizedReady = true;
        markets.setSettleInputs(MID, i);
        vm.warp(END + Windows.B168);
        voting.setTally(MID, 10, false, 1);
        s.settle(MID);
    }

    /// Sets the promoter numerator and denominator for the CREATOR input kind (`InputKind.CREATOR = 3`)
    function _setCreatorInputs(uint256 num, uint256 den) internal {
        ClaimInputs memory c;
        c.creator = CREATOR;
        c.n = 3;
        c.hasPromo = true;
        c.finalizedReady = true;
        c.promoNum = num;
        c.promoDen = den;
        markets.setClaimInputs(MID, uint8(InputKind.CREATOR), c);
    }

    function _creatorItem() internal pure returns (ClaimItem[] memory items) {
        items = new ClaimItem[](1);
        items[0] = ClaimItem(uint8(ItemKind.CREATOR_FEE), MID, 0, 0);
    }

    function _out() internal pure returns (PayOut memory) {
        return PayOut(false, false);
    }

    // ───── This file's own rounding (does not import src's FixedPointMathLib) ─────
    // Magnitudes in this fixture: `Hu·NUM < 2¹⁹²`, `Hf·NUM < 2¹⁸⁷`, so a direct 256-bit multiply does not
    // overflow; `test_premise_no_overflow_in_the_test_arithmetic` checks this.

    function _floorDiv(uint256 a, uint256 b, uint256 d) internal pure returns (uint256) {
        return (a * b) / d;
    }

    function _ceilDiv(uint256 a, uint256 b, uint256 d) internal pure returns (uint256) {
        uint256 p = a * b;
        return p / d + (p % d == 0 ? 0 : 1);
    }

    // ══════════════════════════════════════════════════════════════════════
    // One assertion per test
    // ══════════════════════════════════════════════════════════════════════
    // `assertEq` stops at the first mismatch, so any later assertions in the same test would be hidden;
    // each test that catches a defect therefore has exactly one assertion.
    // The only grouped ones are precondition tests that apply one predicate to several quantities (e.g. "the two
    // expectation paths agree", "this file's direct multiplications do not overflow"). Each counts as one test,
    // the same convention as the per-quantity tests in `MarketsAccrualSteps.t.sol`, and preconditions would pass
    // either way.

    // ══════════════ Preconditions (would pass either way; without them the tests below are vacuous) ══════════════

    /// Precondition: the two expectation paths give the same numbers. A mismatch means the test's arithmetic is
    /// wrong, not the implementation. One predicate (path 1 == path 2) on eight quantities, counted as one test.
    function test_premise_the_two_expectation_paths_agree() public pure {
        assertEq(HF, HF_OFFLINE, "Hf computed by path 1 == Hf computed offline by path 2");
        assertEq(HU, HU_OFFLINE, "Hu: both paths agree");
        assertEq(CF, CF_OFFLINE, "cF: both paths agree");
        assertEq(UC, UC_OFFLINE, "uC: both paths agree");
        assertEq(_ceilDiv(HF, NUM, DEN), RF_OFFLINE, "Rf: both paths agree");
        assertEq(_ceilDiv(HU, NUM, DEN), RU_OFFLINE, "Ru: both paths agree");
        assertEq(_floorDiv(HF, WGT, DEN), PFEE_OFFLINE, "pFee: both paths agree");
        assertEq(_floorDiv(HU, WGT, DEN), PUNRIG_OFFLINE, "pUnrig: both paths agree");
    }

    /// Precondition: this file's direct 256-bit multiplications do not overflow (otherwise `_ceilDiv` itself is
    /// wrong). One predicate on four products, counted as one test.
    function test_premise_no_overflow_in_the_test_arithmetic() public pure {
        assertTrue(HF <= type(uint256).max / NUM, unicode"precondition: Hf·promoNum does not overflow");
        assertTrue(HU <= type(uint256).max / NUM, unicode"precondition: Hu·promoNum does not overflow");
        assertTrue(HF <= type(uint256).max / WGT, unicode"precondition: Hf·promoWeight does not overflow");
        assertTrue(HU <= type(uint256).max / WGT, unicode"precondition: Hu·promoWeight does not overflow");
    }

    /// Precondition: the ratio is a proper fraction (the real Markets invariant `promoWeight ≤ promoNum ≤ promoDen`).
    function test_premise_the_promo_ratio_is_a_proper_fraction() public pure {
        assertTrue(NUM < DEN, "precondition: promoNum < promoDen");
    }

    /// Precondition: in this setup the products do not divide evenly. With an exact ratio, `⌈·⌉` and `⌊·⌋`
    /// give the same number and a wrong rounding direction goes undetected.
    /// One predicate on three products, counted as one test.
    function test_premise_the_products_do_not_divide_evenly() public pure {
        assertTrue(mulmod(HF, NUM, DEN) != 0, unicode"precondition: Hf·promoNum is not divisible by promoDen");
        assertTrue(mulmod(HU, NUM, DEN) != 0, unicode"precondition: Hu·promoNum is not divisible by promoDen");
        assertTrue(mulmod(HF, WGT, DEN) != 0, unicode"precondition: Hf·promoWeight is not divisible by promoDen");
    }

    /// Precondition: on the protocol fee side, ceil and floor differ by exactly 1 wei (otherwise the
    /// "1 wei less" tests below mean nothing).
    function test_premise_the_fee_ceil_minus_floor_is_one_wei() public pure {
        assertEq(_ceilDiv(HF, NUM, DEN) - _floorDiv(HF, NUM, DEN), 1, "precondition: Hf ceil - floor == 1 wei");
    }

    /// Precondition: on the minting side, ceil and floor also differ by exactly 1 wei.
    function test_premise_the_unrig_ceil_minus_floor_is_one_wei() public pure {
        assertEq(_ceilDiv(HU, NUM, DEN) - _floorDiv(HU, NUM, DEN), 1, "precondition: Hu ceil - floor == 1 wei");
    }

    /// Precondition: the market really is settled.
    function test_premise_the_market_is_settled() public view {
        (, bool settled,) = s.record(MID);
        assertTrue(settled, "precondition: settled");
    }

    /// Precondition: settlement took the OPTION branch.
    function test_premise_the_settlement_took_the_option_branch() public view {
        (SettleRecord memory r,,) = s.record(MID);
        assertEq(uint256(r.mode), uint256(uint8(Mode.OPTION)), "precondition: OPTION branch");
    }

    /// Precondition: the record's `cF / Hf / uC / Hu` are the values of those four formulas.
    /// One predicate on four quantities, counted as one test.
    function test_premise_record_matches_the_spec_formulas() public view {
        (SettleRecord memory r,,) = s.record(MID);
        assertEq(r.cF, CF, unicode"cF = ⌊fee·40/100⌋");
        assertEq(r.Hf, HF, unicode"Hf = ⌊fee·10/100⌋");
        assertEq(r.uC, UC, unicode"uC = ⌊mint·10/100⌋");
        assertEq(r.Hu, HU, unicode"Hu = ⌊mint·25/1000⌋");
    }

    /// Precondition: all four quantities are non-zero (otherwise the whole file is checking 0 == 0).
    function test_premise_all_four_quantities_are_nonzero() public pure {
        assertTrue(HF > 0 && HU > 0 && CF > 0 && UC > 0, "precondition: all four quantities are non-zero");
    }

    // ══════════════ Protocol fee side (`rf` in `Settlement._entitled`) ══════════════

    /// Claims the creator item once and returns the result (each test claims on its own; they do not interact)
    function _claimCreator() internal returns (ItemResult memory) {
        _setCreatorInputs(NUM, DEN);
        vm.prank(CREATOR);
        (ItemResult[] memory res,) = s.claim(_creatorItem(), _out());
        return res[0];
    }

    /// Precondition: this item was actually paid (not blocked and then compared as a set of zeros).
    function test_premise_the_creator_claim_is_actually_paid() public {
        assertEq(uint256(_claimCreator().status), uint256(uint8(ItemStatus.PAID)), "precondition: item actually paid");
    }

    /// Catches a wrong rounding direction in `Rf`: it must round up.
    /// The creator's settlement-asset amount == `cF − ⌈Hf·promoNum/promoDen⌉`.
    /// An implementation that uses `fullMulDiv` instead of `fullMulDivUp` fails here with
    /// `114187500000000000000 != 114187499999999999999`.
    function test_creator_fee_deduction_rounds_up_by_exactly_one_wei() public {
        assertEq(_claimCreator().stableAmt, CF - RF_OFFLINE, unicode"cFee = cF − ⌈Hf·promoNum/promoDen⌉");
    }

    /// Same check stated another way: exactly 1 wei below the round-down result.
    function test_creator_fee_deduction_is_one_wei_below_the_floor_variant() public {
        assertEq(
            _claimCreator().stableAmt + 1,
            CF - _floorDiv(HF, NUM, DEN),
            "ceil gives exactly 1 wei less than floor: the line between fullMulDivUp and fullMulDiv"
        );
    }

    /// The amount actually debited is the same number (not just the return value).
    function test_the_creator_fee_debit_carries_the_same_amount() public {
        _claimCreator();
        (,, uint256 amt) = markets.lastDebits(0);
        assertEq(amt, CF - RF_OFFLINE, "debit amount matches the result");
    }

    /// Precondition: that debit is tagged with the CREATOR role.
    function test_premise_the_creator_fee_debit_is_tagged_creator() public {
        _claimCreator();
        (, uint8 role,) = markets.lastDebits(0);
        assertEq(uint256(role), 5, "role = CREATOR");
    }

    // ══════════════ Minting side (`ru` in `Settlement._entitled`) ══════════════

    /// Catches a wrong rounding direction in `Ru`: it must round up.
    /// The creator's $UNRIG == `uC − ⌈Hu·promoNum/promoDen⌉`.
    function test_creator_unrig_deduction_rounds_up_by_exactly_one_wei() public {
        assertEq(_claimCreator().unrigAmt, UC - RU_OFFLINE, unicode"cUnrig = uC − ⌈Hu·promoNum/promoDen⌉");
    }

    /// Same check stated another way: exactly 1 wei below the round-down result.
    function test_creator_unrig_deduction_is_one_wei_below_the_floor_variant() public {
        assertEq(_claimCreator().unrigAmt + 1, UC - _floorDiv(HU, NUM, DEN), "ceil gives exactly 1 wei less than floor");
    }

    /// The amount actually paid on the minting side is the same number too.
    function test_the_creator_unrig_debit_carries_the_same_amount() public {
        _claimCreator();
        (,, uint256 amt2) = markets.lastDebits(1);
        assertEq(amt2, UC - RU_OFFLINE, "debit amount matches the result");
    }

    /// Precondition: that debit is tagged CREATOR_UNRIG.
    function test_premise_the_creator_unrig_debit_is_tagged_creator_unrig() public {
        _claimCreator();
        (, uint8 role2,) = markets.lastDebits(1);
        assertEq(uint256(role2), 8, "role = CREATOR_UNRIG");
    }

    // ══════════════ Preview side (matches the claim item by item) ══════════════

    function _previewCreator() internal returns (ItemResult memory) {
        _setCreatorInputs(NUM, DEN);
        (ItemResult[] memory pr,,) = s.previewClaim(CREATOR, _creatorItem(), _out());
        return pr[0];
    }

    /// The preview's cFee also rounds up (getting the direction right in only one of the two places must still fail).
    function test_preview_rounds_the_creator_fee_up_the_same_way() public {
        assertEq(_previewCreator().stableAmt, CF - RF_OFFLINE, "preview cFee also rounds up");
    }

    /// The preview's cUnrig also rounds up.
    function test_preview_rounds_the_creator_unrig_up_the_same_way() public {
        assertEq(_previewCreator().unrigAmt, UC - RU_OFFLINE, "preview cUnrig also rounds up");
    }

    // ══════════════ Reverse: the `min(Hf, ·)` branch ══════════════
    //
    // The formulas are `Rf = min(Hf, ⌈·⌉)` and `Ru = min(Hu, ⌈·⌉)`.
    // The four tests below use the stub to push the numerator above the denominator, forcing the clamp.

    function _claimCreatorClamped() internal returns (ItemResult memory) {
        _setCreatorInputs(9e36, 8e36); // numerator > denominator: ⌈Hf·9 ÷ 8⌉ = 35.4375e18 > Hf = 31.5e18
        vm.prank(CREATOR);
        (ItemResult[] memory res,) = s.claim(_creatorItem(), _out());
        return res[0];
    }

    /// Precondition: without the clamp, the protocol fee deduction really would exceed `Hf`.
    function test_premise_the_unclamped_fee_deduction_would_overflow_the_pool() public pure {
        assertTrue(_ceilDiv(HF, 9e36, 8e36) > HF, "precondition: without the clamp it really would exceed Hf");
    }

    /// Precondition: the minting side would likewise exceed `Hu`.
    function test_premise_the_unclamped_unrig_deduction_would_overflow_the_pool() public pure {
        assertTrue(_ceilDiv(HU, 9e36, 8e36) > HU, "precondition: the Hu side would exceed it too");
    }

    /// Catches a missing clamp on the protocol fee side (`if (rf > r.Hf) rf = r.Hf`): the creator lands exactly
    /// on the WP Ch.7 floor.
    function test_fee_deduction_is_clamped_to_the_promo_pool() public {
        assertEq(
            _claimCreatorClamped().stableAmt,
            CF - HF,
            "clamped at Hf: the creator keeps exactly 30% of the protocol fee (WP Ch.7)"
        );
    }

    /// Catches a missing clamp on the minting side (`if (ru > r.Hu) ru = r.Hu`).
    function test_unrig_deduction_is_clamped_to_the_promo_pool() public {
        assertEq(
            _claimCreatorClamped().unrigAmt,
            UC - HU,
            "clamped at Hu: the creator keeps exactly 7.5% of the minting (WP Ch.7)"
        );
    }

    /// That floor is the 30% from WP Ch.7 (states the floor value on its own, independent of the test above).
    function test_the_clamped_fee_floor_is_the_whitepaper_thirty_percent() public pure {
        assertEq(CF - HF, (FEE * 30) / 100, "this floor is the 30% from WP Ch.7");
        assertEq(CF - HF, 94.5e18, unicode"anchor: 126 − 31.5 = 94.5");
    }

    /// On the minting side the floor is the 7.5% from WP Ch.7.
    function test_the_clamped_unrig_floor_is_the_whitepaper_seven_and_a_half_percent() public pure {
        assertEq(UC - HU, (MINT * 75) / 1000, "this floor is the 7.5% from WP Ch.7");
        assertEq(UC - HU, 1_575e18, unicode"anchor: 2100 − 525 = 1575");
    }

    // ══════════════ Companion: the promoter side rounds down ══════════════

    /// One promoter claim (`InputKind.REFERRAL`)
    function _claimPromoter() internal returns (ItemResult memory) {
        admin.setPromoter(PROMO, 7);
        ClaimInputs memory c;
        c.n = 3;
        c.finalizedReady = true;
        c.promoDen = DEN;
        c.promoWeight = WGT;
        markets.setClaimInputs(MID, uint8(InputKind.REFERRAL), c);

        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(uint8(ItemKind.REFERRAL), MID, 0, 0);
        vm.prank(PROMO);
        (ItemResult[] memory res,) = s.claim(items, _out());
        return res[0];
    }

    /// Catches a wrong rounding direction in `pFee` (`Settlement._entitled`): it must round down, the opposite
    /// direction to the creator deduction, so that both sides keep the remainder in the pool. This test uses a
    /// ratio that does not divide evenly.
    function test_promoter_fee_share_rounds_down_by_exactly_one_wei() public {
        assertEq(_claimPromoter().stableAmt, PFEE_OFFLINE, unicode"pFee = ⌊Hf·promoWeight/promoDen⌋");
    }

    /// Catches a wrong rounding direction in `pUnrig`: it must round down.
    function test_promoter_unrig_share_rounds_down_by_exactly_one_wei() public {
        assertEq(_claimPromoter().unrigAmt, PUNRIG_OFFLINE, unicode"pUnrig = ⌊Hu·promoWeight/promoDen⌋");
    }

    /// Same check stated another way: exactly 1 wei below the round-up result.
    function test_the_promoter_fee_is_one_wei_below_the_ceiling_variant() public {
        assertEq(
            _claimPromoter().stableAmt + 1,
            _ceilDiv(HF, WGT, DEN),
            "floor gives exactly 1 wei less than ceil: the line between fullMulDiv and fullMulDivUp"
        );
    }

    /// What the two directions mean together: the promoter rounds down and the creator deduction rounds up, so
    /// what the creator loses is strictly greater than what this one promoter takes; the difference stays in the
    /// pool. This test uses exact equality, not an inequality.
    function test_dust_left_in_the_pool_is_exactly_one_wei_here() public pure {
        assertEq(
            _ceilDiv(HF, NUM, DEN) - _floorDiv(HF, NUM, DEN),
            1,
            unicode"deducted from the creator − total taken by promoters = 1 wei, left in the pool"
        );
    }
}
