// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {PayIn, PayOut, ClaimItem, ItemKind, Status} from "../../src/interfaces/UnrigTypes.sol";

/// # Cross-contract conservation: after a full lifecycle, funds and quota balance to the wei
///
/// The other conservation tests in the tree check the hand-built `SettleOrder` against contract balances in
/// `MarketsPayout.t.sol` (reconciling a stub, not the whitepaper's accounting), and the one-way guard
/// "paid ≤ upper bound" in `applySettlement` / `payClaims` (`optionPoolPaid ≤ totalPrincipal + penaltyPool`).
/// A one-way guard only stops overpayment; underpayment, wrong amounts and payment to the wrong party all pass it.
///
/// This file adds the two-way check, running the full path on the 13 real contracts of `Live` (11 of them core):
///   create market → three users buy in → one exits → report → lock → wrap-up → settle → six parties claim.
/// It then checks two things:
///   (1) WP Ch.2 closure: `total fund pool = sum of the options' remaining principal + penalty pool`, and that pool
///       is claimed exactly by the six parties: the four protocol-fee shares (staking pool / Protocol Treasury /
///       Founding Team / creator) + the promoter fee + the winner's principal and profit distribution. Only the
///       integer-division dust is left over.
///   (2) `Token`'s held / minted / available agree with the actual pool balances: after settlement
///       `heldOf(Markets)` is zero; `minted()` equals the actual mint at settlement, 10x the profit pool
///       (WP Ch.6, "Total Supply and Issuance"), split by the four ratios of WP Ch.6, "Distribution" and floored per
///       share (the flooring is the implementation's); ERC-20 `totalSupply` equals the Ecosystem Fund's 2.5B plus
///       this mint; and the market's $UNRIG pool is claimed empty.
///
/// ----- Where the expected values come from (the whitepaper only, never the contracts under test) -----
/// No function of a contract under test is called to obtain an expected value. Only two observed quantities are
/// read from the run:
///   · `EXIT_CASH`: the actual balance increase of the exiting trader's account (a cash flow, not an expected value);
///   · each recipient account's actual balance increase (the very thing being asserted).
/// The total fund pool is computed in the test from the fixture inputs and that cash flow, per WP Ch.2:
///   `gross = remaining principal of all options at expiry + penalty pool`
///   `      = (Σ buy-ins − Σ exit amounts) + Σ (exit amount − net proceeds)`
///   `      = Σ buy-ins − Σ net proceeds`        ← no penalty term, so ln never has to be recomputed
/// The penalty's closed form (`B·ln(M/(M−h))`, WP Ch.1, "1.2 Early Exit and Penalty Pricing") is out of scope
/// here; `test/integration/MarketsExitCash.t.sol` tests it to the wei. This file only relies on the conservation
/// "whatever the exiting trader receives, the pool loses", so the two files do not overlap.
/// Everything else is computed in the test from the whitepaper, rule by rule: profit pool, 15% protocol fee, the fee
/// split, distributable profit, individual net payout (WP Ch.2); amount minted (WP Ch.6; WP Ch.6, "Total Supply
/// and Issuance"); the four $UNRIG shares (WP Ch.6, "Distribution"); promoter weight ratio (WP Ch.7); bond pool
/// (WP Ch.4, "Bond Pool Settlement Rules").
///
/// ----- Why the fixture looks like this (all three points let the expected values close offline) -----
/// 1. Options 0 and 1 are exactly symmetric: two equal buy-ins in the same block, and nothing afterwards.
///    So both options have identical `(W, tI, GI, T, D)`, the weights after wrap-up are `A₀ == A₁`, and the promoter
///    weight ratio is exactly 1/2 : 1/2, giving `pFee_i = ⌊Hf/2⌋` whatever the value of `A`; the test never has to
///    recompute `T`.
/// 2. The exiting trader is on option 2 and exits in full in the same block:
///    `T₂` has not moved, so `froz = h·T₂ − ΔD = 0` and `efroz == efrozP == 0`; option 2's wrap-up weight and
///    promoter weight are both exactly 0 and do not disturb the symmetry of point 1.
///    Meanwhile `B = M − W₂ = 2X ≠ 0`, so a penalty really is charged (non-degenerate).
/// 3. All three buy-ins name the same promoter: `promoNum == promoDen`, so the creator's reduction
///    `rf = ⌈Hf·num/den⌉` (WP Ch.7) is exactly `Hf`; the creator gets `cF − Hf`, and the two add up to exactly `cF`.
///
/// ----- Dust (the few wei left by integer division) -----
/// The three fee ratios of WP Ch.2 and the two 1/2 promoter ratios of WP Ch.7 are all rounded down in the
/// implementation (the whitepaper says nothing about rounding; remainders stay in the pool as dust, none of it is
/// minted, and there is no dust recipient). So the closure has a `POOL_DUST` term computed by the test itself
/// (ratios per the whitepaper, rounding per the implementation):
///   `POOL_DUST = fee − (⌊.40f⌋ + ⌊.20f⌋ + ⌊.40f⌋) + (Hf − 2⌊Hf/2⌋)`
/// It is not "whatever is left counts as right": C2 (`test_market_pool_is_emptied_down_to_the_rounding_dust`) pins
/// the pool's final balance to exactly this number.
///
/// ----- One assertion per test -----
/// A defect fails the first assertion it hits, and any later assertions packed into the same test never run.
/// Each `test_` below has a single assertion that catches defects; the precondition tests only show the fixture is
/// non-degenerate, and a precondition by itself catches no defect.
contract CrossPoolConservationOptionTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B); // option 0: the only winning position
    address constant DAVE = address(0xDA7E); // option 1: loses; same amount and block as BOB (symmetry)
    address constant CAROL = address(0xCA401); // option 2: exits in full in the same block, only to create a penalty
    address constant P1 = address(0x9201); // the only promoter; all three buy-ins name it

    uint256 constant T0 = 1_700_000_000;
    /// One buy-in each on options 0 and 1; they must be equal (the source of the symmetry)
    uint256 constant X = 1_000e18;
    /// The buy-in on option 2: the exiting trader's principal
    uint256 constant C = 400e18;

    /// WP Ch.6, "Total Supply and Issuance": hard cap 50B = market minting 42.5B + Early Rewards 5B
    /// + Ecosystem Fund 2.5B (the only premint)
    uint256 constant FUND_SUPPLY = 2_500_000_000e18; // only premint: Ecosystem Fund 2.5B (WP Ch.6, "Ecosystem Fund")
    uint256 constant MARKET_MINT_CAP = 42_500_000_000e18;
    /// WP Ch.3: creation fee 50 + creator bond 100
    uint256 constant BOND_ = 100e18; // WP Ch.3: every bond is 100

    uint40 START;
    uint40 END;
    uint256 mid;
    uint32 pid1;

    /// Actual balance increase of the exiting trader's account (observed, not an expected value)
    uint256 EXIT_CASH;

    struct Flow {
        uint256 stakeCash;
        uint256 treasuryCash;
        uint256 teamCash;
        uint256 winnerCash;
        uint256 creatorFeeCash;
        uint256 promoCash;
        uint256 creatorBondCash;
        uint256 poolLeft;
        uint256 mintedAfter;
        uint256 heldAfter;
        uint256 supplyAfter;
        uint256 unrigTreasury;
        uint256 unrigTeam;
        uint256 unrigBob;
        uint256 unrigCreator;
        uint256 unrigPromo;
        uint256 unrigLeft;
    }

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        fund(BOB);
        fund(DAVE);
        fund(CAROL);

        vm.prank(P1);
        admin.registerPromoter();
        pid1 = admin.promoterId(P1);

        START = uint40(T0);
        END = uint40(T0 + 60 days);
        mid = createMarket(CREATOR, 0, START, END, 3);

        // Same block: equal buy-ins on options 0 and 1; option 2 buys in and immediately exits in full
        vm.warp(T0 + 1 hours);
        vm.prank(BOB);
        markets.buyIn(mid, 0, X, P1, PayIn.STABLE);
        vm.prank(DAVE);
        markets.buyIn(mid, 1, X, P1, PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(mid, 2, C, P1, PayIn.STABLE);

        uint256 b0 = stable.balanceOf(CAROL);
        vm.prank(CAROL);
        markets.exit(mid, 2, pid1, C, 0, PayOut(false, false));
        EXIT_CASH = stable.balanceOf(CAROL) - b0;
    }

    // ======================================================================
    // Expected values: all computed in the test from the whitepaper. The only runtime input is the EXIT_CASH
    // cash flow.
    // ======================================================================

    /// WP Ch.2: `gross = sum of the options' remaining principal + penalty pool = Σ buy-ins − Σ net proceeds`
    function _gross() internal view returns (uint256) {
        return X + X + C - EXIT_CASH;
    }

    /// WP Ch.2: profit pool = total fund pool − all winners' principal (option 0 holds only BOB's X)
    function _profit() internal view returns (uint256) {
        return _gross() - X;
    }

    /// WP Ch.2: protocol fee = profit pool × 15%
    function _fee() internal view returns (uint256) {
        return (_profit() * 15) / 100;
    }

    /// WP Ch.2: distributable profit = profit pool − protocol fee
    function _dist() internal view returns (uint256) {
        return _profit() - _fee();
    }

    /// WP Ch.2: creator 40%
    function _cF() internal view returns (uint256) {
        return (_fee() * 40) / 100;
    }

    /// WP Ch.7: the promoter gets 10% of the protocol fee
    function _Hf() internal view returns (uint256) {
        return (_fee() * 10) / 100;
    }

    /// WP Ch.6; WP Ch.6, "Total Supply and Issuance": amount minted = 10x the profit pool's USDC equivalent
    /// (this market is DAI-denominated, so the equivalent is the amount itself)
    function _mint() internal view returns (uint256) {
        return 10 * _profit();
    }

    /// WP Ch.7: the promoter's 2.5% of the $UNRIG mint
    function _Hu() internal view returns (uint256) {
        return (_mint() * 25) / 1000;
    }

    /// Integer-division dust (stays in the pool; there is no dust recipient):
    /// the gap between `fee` and the sum of the three WP Ch.2 ratios, each rounded down (the rounding is the
    /// implementation's), plus the gap between `Hf` and the two WP Ch.7 1/2 ratios rounded down.
    function _poolDust() internal view returns (uint256) {
        uint256 f = _fee();
        uint256 three = (f * 40) / 100 + (f * 20) / 100 + (f * 40) / 100;
        uint256 h = _Hf();
        return (f - three) + (h - 2 * (h / 2));
    }

    // ======================================================================
    // Lifecycle
    // ======================================================================

    /// `tolerant`: this file measures money, not the way an implementation fails.
    /// If a claim amount is changed to 0, `claim` reverts the whole batch with `NothingToClaim` (nothing in the batch
    /// to claim), and a bare revert or crash does not count as catching the defect. So the revert is swallowed here
    /// and only the balance difference is read, so the failure lands on each test's value assertion below.
    function _claim(address who, uint8 kind, uint256 a, uint256 b, bool tolerant)
        internal
        returns (uint256 gotStable, uint256 gotUnrig)
    {
        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(kind, mid, a, b);
        uint256 s0 = stable.balanceOf(who);
        uint256 u0 = unrig.balanceOf(who);
        vm.prank(who);
        if (tolerant) {
            try settlement.claim(items, PayOut(false, false)) {} catch {}
        } else {
            settlement.claim(items, PayOut(false, false));
        }
        gotStable = stable.balanceOf(who) - s0;
        gotUnrig = unrig.balanceOf(who) - u0;
    }

    /// Report → lock → wrap-up of the three options used
    function _lockAndFinalize() internal {
        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        outcome.report(mid, 0, PayIn.STABLE);
        vm.warp(uint256(END) + 14 hours);
        markets.finalizeOption(mid, 0);
        markets.finalizeOption(mid, 1);
        markets.finalizeOption(mid, 2);
    }

    /// Runs the whole path and collects the actual balance increase of every payment
    function _lifecycle() internal returns (Flow memory f) {
        _lockAndFinalize();

        uint256 s0 = stable.balanceOf(address(staking));
        uint256 t0 = stable.balanceOf(TREASURY);
        uint256 m0 = stable.balanceOf(TEAM);
        uint256 ut0 = unrig.balanceOf(TREASURY);
        uint256 um0 = unrig.balanceOf(TEAM);

        settlement.settle(mid);

        f.stakeCash = stable.balanceOf(address(staking)) - s0;
        f.treasuryCash = stable.balanceOf(TREASURY) - t0;
        f.teamCash = stable.balanceOf(TEAM) - m0;
        f.unrigTreasury = unrig.balanceOf(TREASURY) - ut0;
        f.unrigTeam = unrig.balanceOf(TEAM) - um0;
        f.mintedAfter = unrig.minted();
        f.heldAfter = unrig.heldOf(address(markets));
        f.supplyAfter = unrig.totalSupply();

        (f.winnerCash, f.unrigBob) = _claim(BOB, uint8(ItemKind.POSITION), 0, pid1, true);
        (f.creatorFeeCash, f.unrigCreator) = _claim(CREATOR, uint8(ItemKind.CREATOR_FEE), 0, 0, true);
        (uint256 c0, uint256 u0_) = _claim(P1, uint8(ItemKind.REFERRAL), 0, 0, true);
        (uint256 c1, uint256 u1_) = _claim(P1, uint8(ItemKind.REFERRAL), 1, 0, true);
        f.promoCash = c0 + c1;
        f.unrigPromo = u0_ + u1_;
        // The creator's total from the bond pool = BOND (bonds posted separately) + CREATOR_BOND (the creator's share)
        (c0,) = _claim(CREATOR, uint8(ItemKind.BOND), 0, 0, true);
        (c1,) = _claim(CREATOR, uint8(ItemKind.CREATOR_BOND), 0, 0, true);
        f.creatorBondCash = c0 + c1;

        f.poolLeft = stable.balanceOf(address(markets));
        f.unrigLeft = unrig.balanceOf(address(markets));
    }

    // ======================================================================
    // Preconditions: these only show the fixture is not degenerate and catch no defect by themselves
    // ======================================================================

    /// The exit really paid a penalty, and was not a full forfeit; otherwise `gross` degenerates to `Σ buy-ins` and
    /// the closure is vacuous.
    function test_exit_really_paid_a_penalty() public view {
        assertTrue(EXIT_CASH > 0, "precondition: the exiting trader did receive funds (net proceeds nonzero)");
        assertTrue(EXIT_CASH < C, "precondition: a penalty was paid (received strictly less than the exit amount)");
        assertTrue(_gross() > X + X, unicode"precondition: penalty reached the pool, gross > Σ remaining principal");
    }

    /// Options 0 and 1 are exactly symmetric: the whole basis of the 1/2 : 1/2 promoter weight ratio.
    function test_two_options_are_symmetric() public {
        _lockAndFinalize();
        uint256 a0 = markets.optionView(mid, 0).profitWeightTotal;
        uint256 a1 = markets.optionView(mid, 1).profitWeightTotal;
        assertTrue(a0 > 0, "precondition: option 0 really accrued weight (otherwise it takes the Gw == 0 branch)");
        assertEq(a1, a0, "precondition: the two options' weights after wrap-up are equal to the wei");
        assertEq(markets.optionView(mid, 2).profitWeightTotal, 0, "precondition: option 2 fully exited, weight 0");
    }

    /// Full exit in the same block ⇒ frozen weight 0 ⇒ option 2 does not disturb the symmetry; `promoNum == promoDen`.
    function test_frozen_weight_is_zero_and_all_buy_ins_are_promoted() public {
        _lockAndFinalize();
        assertEq(markets.marketView(mid).efroz, 0, "precondition: exit in the same block, frozen weight 0");
        assertEq(markets.marketView(mid).efrozP, 0, "precondition: promoted frozen weight also 0");
        assertEq(
            markets.marketView(mid).promoNum,
            markets.marketView(mid).promoDen,
            "precondition: all three buy-ins name one promoter, ratio 1 (creator reduction exactly Hf)"
        );
    }

    /// Expected values are non-degenerate: protocol fee, promoter fee and distributable profit are all nonzero;
    /// otherwise the tests below are vacuous 0 == 0 checks.
    function test_expected_values_are_not_degenerate() public view {
        assertTrue(_fee() > 0, "precondition: protocol fee nonzero");
        assertTrue(_Hf() > 0, "precondition: promoter share nonzero");
        assertTrue(_dist() > 0, "precondition: distributable profit nonzero");
        assertTrue(_mint() > 0, "precondition: amount minted nonzero");
    }

    // ======================================================================
    // (1) WP Ch.2 closure: the total fund pool is claimed exactly by the six parties
    // ======================================================================

    /// C1: the main claim of this file. The total fund pool of WP Ch.2, minus the four protocol-fee shares (staking
    /// pool / Protocol Treasury / Founding Team / creator), the promoter fee, and the winner's principal and profit
    /// distribution, leaves only integer-division dust.
    ///
    /// The left side, `gross`, is computed per WP Ch.2 from the fixture inputs and the exiting trader's cash flow; the
    /// six terms on the right are all real balance increases of the receiving accounts. Any underpayment, wrong
    /// amount or payment to the wrong party fails this test. The existing
    /// `optionPoolPaid ≤ totalPrincipal + penaltyPool` is a one-way guard that only stops overpayment; this test
    /// guards both directions.
    function test_whitepaper_pool_closes_on_the_real_chain() public {
        Flow memory f = _lifecycle();
        assertEq(
            f.winnerCash + f.stakeCash + f.treasuryCash + f.teamCash + f.creatorFeeCash + f.promoCash + _poolDust(),
            _gross(),
            "four protocol-fee shares + promoter fee + winner principal and profit + dust == total fund pool"
        );
    }

    /// C2: the money leaves this market's pool, not somewhere else (WP Ch.2).
    /// Kept separate from C1: if C1 is fooled by one party taking too much and another too little (the total still
    /// right), the pool's final balance is still right too; but if the total is wrong, this test fails at once.
    /// It asserts Markets' final balance of the settlement asset: option pools and bond pool are both claimed, only
    /// dust remains.
    function test_market_pool_is_emptied_down_to_the_rounding_dust() public {
        Flow memory f = _lifecycle();
        assertEq(f.poolLeft, _poolDust(), "pool claimed empty, only the integer-division dust left");
    }

    /// C3: the winner's net payout = principal repayment + profit distribution (WP Ch.2).
    /// Option 0 holds only BOB's position, so `individual allocation weight == total allocation weight of all
    /// winners`, the WP Ch.2 share is exactly 1 and the profit distribution is the whole distributable profit; `T`
    /// need not be recomputed.
    function test_winner_receives_principal_plus_the_whole_distributable() public {
        Flow memory f = _lifecycle();
        assertEq(f.winnerCash, X + _dist(), "the only winning position gets principal + all distributable profit");
    }

    /// C4: staking pool 40% (WP Ch.2). Paid out during settlement itself, not through a claim.
    function test_staking_gets_forty_percent_of_the_fee() public {
        Flow memory f = _lifecycle();
        assertEq(f.stakeCash, (_fee() * 40) / 100, "staking pool 40%");
    }

    /// C5: Protocol Treasury 20% (WP Ch.2).
    /// This test also catches a bond pool misjudged as having no supporter of the winning option and sent whole
    /// (100) to the treasury: the treasury's amount would then be 100e18 higher (the converse of WP Ch.4, "Bond Pool
    /// Settlement Rules").
    function test_treasury_gets_twenty_percent_of_the_fee() public {
        Flow memory f = _lifecycle();
        assertEq(f.treasuryCash, (_fee() * 20) / 100, "Protocol Treasury 20%, with no bond pool money mixed in");
    }

    /// C6: the Founding Team takes no share of the protocol fee (WP Ch.2: the fee is split among the creator, the
    /// staking pool and the Protocol Treasury only).
    function test_team_gets_no_share_of_the_fee() public {
        Flow memory f = _lifecycle();
        assertEq(f.teamCash, 0, "the Founding Team takes no protocol fee");
    }

    /// C7: creator 40% minus the promoter's share (WP Ch.2; WP Ch.7).
    /// Here all three buy-ins name one promoter, ratio 1, so the creator's whole 40% drops to 30%: `cF − Hf`.
    function test_creator_fee_is_forty_percent_minus_the_promoter_cut() public {
        Flow memory f = _lifecycle();
        assertEq(f.creatorFeeCash, _cF() - _Hf(), unicode"creator 40% → 30%, reduction exactly Hf");
    }

    /// C8: the promoter gets ⌊Hf/2⌋ on each of the two options (WP Ch.7).
    /// The 1/2 ratio comes from the fixture's symmetry (`test_two_options_are_symmetric`), not from the weights'
    /// values.
    function test_promoter_gets_half_of_Hf_on_each_symmetric_option() public {
        Flow memory f = _lifecycle();
        assertEq(f.promoCash, 2 * (_Hf() / 2), unicode"promoter weight ratio 1/2, ⌊Hf/2⌋ on each option");
    }

    /// C9: the whole bond pool goes to the creator (WP Ch.4, "Bond Pool Settlement Rules").
    /// Bond pool = the creator's initial bond = 1 × 100; the winning option has only the creator's share, so at a 1/1
    /// share ratio it takes the whole pool. This test catches the creator's share being left out of that option's
    /// share denominator: the share total would be 0, settlement would send the whole pool (100) to the treasury, and
    /// the creator would get nothing.
    function test_creator_bond_share_is_the_whole_bond_pool() public {
        Flow memory f = _lifecycle();
        assertEq(f.creatorBondCash, BOND_, "the only share on the winning option takes the whole bond pool of 100");
    }

    // ======================================================================
    // (2) Token's held / minted / available agree with the actual pool balances
    // ======================================================================

    /// T1: the quota `Token` records as held == the reservation on `Markets`' books (WP Ch.6, "Total Supply and
    /// Issuance").
    /// Each contract keeps its own books; if any buy-in, exit or settlement leaves them out of sync, this test fails
    /// at once. The global quota is the only gate on $UNRIG minting; if this breaks, $UNRIG is over-issued.
    function test_token_held_equals_markets_reserved_after_the_buy_ins() public view {
        assertEq(
            unrig.totalHeld(),
            markets.marketView(mid).reserved,
            "global held == this market's reservation (Markets is the only minter)"
        );
    }

    /// T2: held drops to zero after settlement (WP Ch.6, "Total Supply and Issuance": excess reservation is released
    /// automatically).
    /// Kept separate from T1: T1 runs after the buy-ins, T2 after settlement, one test at each end.
    function test_nothing_stays_held_after_settlement() public {
        Flow memory f = _lifecycle();
        assertEq(f.heldAfter, 0, "actual mint at settlement is 10x the profit pool; all excess reservation released");
    }

    /// T3: `Markets`' reservation is cleared after settlement too.
    /// The other side of T2: one reads `Token`, the other `Markets`. Asserting both separately catches an
    /// implementation that clears only one side.
    function test_markets_reserved_is_cleared_after_settlement() public {
        _lifecycle();
        assertEq(markets.marketView(mid).reserved, 0, "after settlement the market holds no quota");
    }

    /// T4: amount actually minted == the actual mint at settlement, 10x the profit pool (WP Ch.6, "Total Supply and
    /// Issuance"), split by the four ratios and floored per share (the flooring is the implementation's).
    /// WP Ch.6: amount minted = 10x the market's profit pool in USDC equivalent;
    /// WP Ch.6, "Distribution": traders 70% / creator 10% / Protocol Treasury 15% / Founding Team 5%. Each share is
    /// rounded down and the remainder is not minted; that rounding rule is the implementation's (the whitepaper does
    /// not specify it). Ratios per the whitepaper, rounding per the implementation, computed by the test itself; no
    /// number is taken from the implementation.
    function test_minted_equals_ten_times_the_profit_pool_after_the_four_floors() public {
        Flow memory f = _lifecycle();
        uint256 m = _mint();
        uint256 exp = (m * 70) / 100 + (m * 10) / 100 + (m * 15) / 100 + (m * 5) / 100;
        assertEq(f.mintedAfter, exp, unicode"amount minted = 10 × profit pool, each of the four shares floored");
    }

    /// T5: ERC-20 total supply == Ecosystem Fund 2.5B + amount minted on the ledger + Early Rewards minted
    /// (WP Ch.6, "Total Supply and Issuance").
    /// It spans the two sets of numbers inside `Token`: the ERC-20 supply and the mint ledger. Without it, neither
    /// "minted but not recorded" nor "recorded but not minted" would show.
    function test_total_supply_equals_fund_supply_plus_ledger_minted() public {
        Flow memory f = _lifecycle();
        assertEq(unrig.earlyRewardsMinted(), 0, "Early Rewards are only recorded; none minted before the stage ends");
        assertEq(
            f.supplyAfter,
            FUND_SUPPLY + f.mintedAfter + 0,
            "total supply = Ecosystem Fund 2.5B + cumulative market mint + Early Rewards minted (0)"
        );
    }

    /// T6: global available quota == market minting cap − minted − held (WP Ch.6, "Total Supply and Issuance").
    /// After settlement held is 0, so the available quota must come back to exactly `42.5B − minted`.
    function test_available_returns_to_event_cap_minus_minted() public {
        Flow memory f = _lifecycle();
        assertEq(
            unrig.available(),
            MARKET_MINT_CAP - f.mintedAfter,
            unicode"available quota = 42.5B − minted (held cleared)"
        );
    }

    /// T7: the Protocol Treasury's 15% of $UNRIG is minted directly to it (WP Ch.6, "Distribution").
    function test_treasury_unrig_is_fifteen_percent_of_the_mint() public {
        Flow memory f = _lifecycle();
        assertEq(f.unrigTreasury, (_mint() * 15) / 100, "Protocol Treasury 15%");
    }

    /// T8: the Founding Team's 5% of $UNRIG is minted directly to it (WP Ch.6, "Distribution").
    function test_team_unrig_is_five_percent_of_the_mint() public {
        Flow memory f = _lifecycle();
        assertEq(f.unrigTeam, (_mint() * 5) / 100, "Founding Team 5%");
    }

    /// T9: the traders' 70% all goes to the only winning position (WP Ch.6, "Distribution").
    /// Same weights as the profit distribution; here the share is exactly 1.
    function test_winner_takes_the_whole_seventy_percent_trader_share() public {
        Flow memory f = _lifecycle();
        assertEq(f.unrigBob, (_mint() * 70) / 100, "traders 70%, all to the only position");
    }

    /// T10: creator 10% minus the promoter's 2.5% (WP Ch.6, "Distribution"; WP Ch.7).
    function test_creator_unrig_is_ten_percent_minus_the_promoter_two_and_a_half() public {
        Flow memory f = _lifecycle();
        uint256 m = _mint();
        assertEq(f.unrigCreator, (m * 10) / 100 - (m * 25) / 1000, unicode"creator 10% → 7.5%");
    }

    /// T11: the promoter gets ⌊Hu/2⌋ on each of the two options (WP Ch.7).
    function test_promoter_unrig_is_half_of_Hu_on_each_option() public {
        Flow memory f = _lifecycle();
        assertEq(f.unrigPromo, 2 * (_Hu() / 2), unicode"promoter 2.5% of the $UNRIG mint, ⌊Hu/2⌋ on each option");
    }

    /// T12: the market's $UNRIG pool is claimed empty, leaving only integer-division dust (WP Ch.6, "Distribution").
    /// Minted into the market vault: traders 70% + creator 10%. Claimed: winner 70% + creator (10% − 2.5%) +
    /// promoter 2⌊Hu/2⌋, so the difference can only be the odd wei of `Hu`.
    /// This catches the $UNRIG pool being over-claimed (later claimants hit `MarketPoolShort`) or under-claimed
    /// (tokens locked forever).
    function test_market_unrig_pool_is_emptied_to_the_odd_wei() public {
        Flow memory f = _lifecycle();
        uint256 h = _Hu();
        assertEq(f.unrigLeft, h - 2 * (h / 2), "$UNRIG pool claimed empty, only the odd wei of Hu left");
    }
}

/// # Cross-contract conservation (2): Void settlement leaves not a single wei in the protocol
///
/// WP Ch.4, "5. Special Cases"; WP Ch.4, "Timeline Overview"; WP Ch.8, "Economic Consequences of Void": when Void is
/// confirmed as the final result, position holders get their principal back in full, penalties already paid by early
/// exiters are refunded too, no protocol fee is charged and no $UNRIG is minted.
/// WP Ch.6, "Total Supply and Issuance" (last sentence): in abnormal settlement the market's reserved quota is released
/// in full back to the available pool.
/// WP Ch.8, "Economic Consequences of Void": participants who supported Void in local reporting share the whole bond
/// pool; the creator bond stays in the pool on the losing side.
///
/// Conservation on this branch is stricter than on the OPTION branch: no ratios and no rounding. Markets' final
/// balance of the settlement asset must be exactly 0, `minted()` exactly 0, and the available quota exactly back to
/// 42.5B.
///
/// It pins the refund accounting: `netOwed = Σ principal − Σ net proceeds` (WP Ch.8, "Economic Consequences of
/// Void").
///
/// Expected values again come only from the whitepaper and the fixture inputs, plus the exiting trader's observed
/// cash flow:
///   · a trader who never exited gets back `principal`;
///   · a trader who exited gets back `principal − net proceeds received` (i.e. remaining principal + penalty already
///     paid, since penalty paid = exit amount − net proceeds).
contract CrossPoolConservationVoidTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B); // option 0, never exits
    address constant CAROL = address(0xCA401); // option 1, partially exits midway
    address constant GRACE = address(0x67ACE); // backup reporter, reports Void

    uint256 constant T0 = 1_700_000_000;
    uint256 constant X = 1_000e18;
    uint256 constant C = 400e18;
    uint256 constant H = 150e18; // exit amount of the partial exit: remaining principal and penalty paid both nonzero

    uint256 constant FUND_SUPPLY = 2_500_000_000e18; // only premint: Ecosystem Fund 2.5B (WP Ch.6, "Ecosystem Fund")
    uint256 constant MARKET_MINT_CAP = 42_500_000_000e18;
    uint256 constant BOND_ = 100e18; // WP Ch.3: every bond is 100

    uint40 START;
    uint40 END;
    uint256 mid;
    uint256 EXIT_CASH;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        fund(BOB);
        fund(CAROL);
        fund(GRACE);

        START = uint40(T0);
        END = uint40(T0 + 60 days);
        mid = createMarket(CREATOR, 0, START, END, 3);

        vm.warp(T0 + 1 hours);
        vm.prank(BOB);
        markets.buyIn(mid, 0, X, address(0), PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(mid, 1, C, address(0), PayIn.STABLE);

        vm.warp(T0 + 5 days);
        uint256 b0 = stable.balanceOf(CAROL);
        vm.prank(CAROL);
        markets.exit(mid, 1, 0, H, 0, PayOut(false, false));
        EXIT_CASH = stable.balanceOf(CAROL) - b0;
    }

    /// WP Ch.2: `gross = Σ buy-ins − Σ net proceeds`
    function _gross() internal view returns (uint256) {
        return X + C - EXIT_CASH;
    }

    /// WP Ch.8, "Economic Consequences of Void": a trader who exited gets back current principal + penalty paid
    /// = `principal − net proceeds received`
    function _carolRefund() internal view returns (uint256) {
        return C - EXIT_CASH;
    }

    /// As above: swallow the revert and read only the balance difference, so the failure lands on the value assertion
    /// (a bare revert does not count as catching the defect).
    function _claim(address who, uint8 kind, uint256 a, uint256 b, bool tolerant) internal returns (uint256 got) {
        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(kind, mid, a, b);
        uint256 s0 = stable.balanceOf(who);
        vm.prank(who);
        if (tolerant) {
            try settlement.claim(items, PayOut(false, false)) {} catch {}
        } else {
            settlement.claim(items, PayOut(false, false));
        }
        got = stable.balanceOf(who) - s0;
    }

    /// Void is reported in the Backup Reporting Period (WP Ch.4, "5. Special Cases": the creator cannot report Void;
    /// other users can after 12 hours), the 12-hour verification window runs out, and Void locks locally.
    function _lockVoid() internal {
        vm.warp(uint256(END) + 13 hours);
        vm.prank(GRACE);
        outcome.report(mid, 3, PayIn.STABLE); // option == n == 3 is Void
        vm.warp(uint256(END) + 26 hours);
    }

    struct VFlow {
        uint256 bobRefund;
        uint256 carolRefund;
        uint256 graceBond;
        uint256 creatorBond;
        uint256 poolLeft;
        uint256 minted;
        uint256 held;
        uint256 available;
        uint256 unrigLeft;
        uint256 treasuryGot;
    }

    function _lifecycle() internal returns (VFlow memory f) {
        _lockVoid();
        uint256 t0 = stable.balanceOf(TREASURY);
        settlement.settle(mid);
        f.treasuryGot = stable.balanceOf(TREASURY) - t0;

        f.bobRefund = _claim(BOB, uint8(ItemKind.POSITION), 0, 0, true);
        f.carolRefund = _claim(CAROL, uint8(ItemKind.POSITION), 0, 0, true);
        f.graceBond = _claim(GRACE, uint8(ItemKind.BOND), 0, 0, true);
        f.creatorBond = _claim(CREATOR, uint8(ItemKind.BOND), 0, 0, true)
            + _claim(CREATOR, uint8(ItemKind.CREATOR_BOND), 0, 0, true); // sum: the creator's total from the bond pool

        f.poolLeft = stable.balanceOf(address(markets));
        f.minted = unrig.minted();
        f.held = unrig.totalHeld();
        f.available = unrig.available();
        f.unrigLeft = unrig.balanceOf(address(markets));
    }

    // ===== Preconditions =====

    /// The fixture is not degenerate: the exit really is partial, leaving both remaining principal and penalty paid
    /// nonzero.
    function test_partial_exit_leaves_both_principal_and_penalty() public view {
        assertTrue(EXIT_CASH > 0, "precondition: the exiting trader received net proceeds");
        assertTrue(EXIT_CASH < H, "precondition: a penalty was paid");
        assertTrue(
            _carolRefund() > C - H, "precondition: refund strictly exceeds remaining principal (penalty refunded)"
        );
    }

    /// The market really locks on Void (result index == number of options n).
    function test_market_really_locks_on_void() public {
        _lockVoid();
        (uint8 st, uint8 result,,) = outcome.resolution(mid);
        assertEq(uint256(st), uint256(uint8(Status.LOCKED)), "precondition: locked");
        assertEq(uint256(result), 3, "precondition: the locked result is Void (index == n)");
    }

    // ===== Tests that catch defects =====

    /// V1: a trader who never exited is refunded the principal in full (WP Ch.4, "5. Special Cases";
    /// WP Ch.8, "Economic Consequences of Void").
    function test_untouched_trader_is_refunded_in_full() public {
        VFlow memory f = _lifecycle();
        assertEq(f.bobRefund, X, "Void: position holder refunded the principal in full");
    }

    /// V2: a trader who exited gets back remaining principal + penalty paid (WP Ch.4, "Timeline Overview";
    /// WP Ch.8, "Economic Consequences of Void").
    /// This test pins the refund accounting: deducting the penalty from `netOwed` at exit, or halving the refund,
    /// fails it.
    function test_exited_trader_gets_back_principal_plus_the_penalty_paid() public {
        VFlow memory f = _lifecycle();
        assertEq(f.carolRefund, _carolRefund(), "penalty already paid by an early exiter is refunded too");
    }

    /// V3: the two refunds add up to exactly the total fund pool (WP Ch.2; WP Ch.8,
    /// "Economic Consequences of Void").
    /// Void charges no protocol fee and mints nothing, so the closure has no rounding dust at all: equal to the wei.
    function test_refunds_close_exactly_onto_the_pool() public {
        VFlow memory f = _lifecycle();
        assertEq(f.bobRefund + f.carolRefund, _gross(), "all refunds == total fund pool, to the wei");
    }

    /// V4: Void charges no protocol fee (WP Ch.4, "5. Special Cases"; WP Ch.8,
    /// "Economic Consequences of Void"): nothing may go to the treasury at settlement.
    function test_void_pays_no_protocol_fee_to_the_treasury() public {
        VFlow memory f = _lifecycle();
        assertEq(f.treasuryGot, 0, "Void charges no protocol fee");
    }

    /// V5: whoever supported Void shares the whole bond pool (WP Ch.8, "Economic Consequences of Void").
    /// Pool = creator 100 + backup reporter 100 = 200, all to GRACE, the only Void supporter.
    function test_the_void_reporter_takes_the_whole_bond_pool() public {
        VFlow memory f = _lifecycle();
        assertEq(f.graceBond, 2 * BOND_, "Void supporters share the whole bond pool");
    }

    /// V6: the creator bond stays in the pool on the losing side (WP Ch.8, "Economic Consequences of Void"); not a
    /// single wei of it can be claimed back.
    function test_creator_bond_is_forfeited_into_the_pool() public {
        VFlow memory f = _lifecycle();
        assertEq(f.creatorBond, 0, "the creator bond stays in the bond pool on the losing side");
    }

    /// V7: Markets' final balance of the settlement asset is exactly 0 (WP Ch.8, "Economic Consequences of Void").
    /// In: `150 + X + C + 100`; out: `50 creation fee + net proceeds + two refunds + 200 bonds`; the two sides cancel
    /// to the wei. The Void branch has no ratio arithmetic, so not even one wei of dust may remain.
    function test_market_holds_nothing_after_a_void_settlement() public {
        VFlow memory f = _lifecycle();
        assertEq(f.poolLeft, 0, "after Void, not a single wei may stay in the protocol");
    }

    /// V8: Void mints no $UNRIG (WP Ch.4, "5. Special Cases"; WP Ch.6; WP Ch.8,
    /// "Economic Consequences of Void").
    function test_void_mints_no_unrig() public {
        VFlow memory f = _lifecycle();
        assertEq(f.minted, 0, "abnormal settlement mints no $UNRIG");
    }

    /// V9: the reserved quota is released in full back to the available pool (WP Ch.6, "Total Supply and Issuance",
    /// last sentence).
    /// This guards against quota appearing out of thin air: the available quota must come back to exactly 42.5B. One
    /// wei more is over-issuance; one wei less is quota lost forever.
    function test_all_reserved_quota_returns_to_the_global_pool() public {
        VFlow memory f = _lifecycle();
        assertEq(
            f.available,
            MARKET_MINT_CAP,
            "abnormal settlement releases the market's reserved quota in full back to the available pool"
        );
    }

    /// V10: held drops to zero (WP Ch.6, "Total Supply and Issuance"). Separate from V9: V9 reads the available
    /// quota, V10 reads held.
    function test_nothing_stays_held_after_a_void_settlement() public {
        VFlow memory f = _lifecycle();
        assertEq(f.held, 0, "after Void, global held is 0");
    }

    /// V11: total supply unchanged (WP Ch.6, "Total Supply and Issuance"): Void mints nothing, so the ERC-20 supply
    /// is still the Ecosystem Fund's 2.5B.
    function test_total_supply_is_still_just_the_fund_supply() public {
        _lifecycle();
        assertEq(
            unrig.totalSupply(), FUND_SUPPLY, "Void mints nothing; total supply is still the Ecosystem Fund's 2.5B"
        );
    }
}
