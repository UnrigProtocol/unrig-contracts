// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {PayIn, PayOut, ClaimItem, ItemKind, SettleRecord} from "../../src/interfaces/UnrigTypes.sol";
import {Vm} from "../base/Vm.sol";

/// # Winners' total allocation weight is 0: settled like zero winners
///
/// When the winning option has principal but its total allocation weight is 0 (there was never any principal on
/// the other side while the winners held their positions):
///   · winners get their principal back (WP Ch.2: principal is set aside before any fee);
///   · the protocol fee is taken and split as usual among the creator, the staking pool, the Protocol Treasury and
///     the promoter (WP Ch.2; WP Ch.7); the team gets no share of the protocol fee;
///   · the profit left after the protocol fee goes to the Protocol Treasury;
///   · no $UNRIG is minted at all and the reservation is released in full (WP Ch.4, "5. Special Cases"; WP Ch.6;
///     WP Ch.6, "Distribution": the traders' 70% goes only to winners, by allocation weight).
///
/// Runs the full path on the 13 real contracts of `Live` (11 of them core):
///   DAVE buys option 1 and CAROL option 2 (same block, equal amounts, both with promoter P1) → both accrue weight
///   against each other → on day 10 both exit in full, one after the other
///   (DAVE first, paying a penalty that stays in the pool; CAROL last, with no principal left on the other side, so
///   she pays no penalty; both frozen weights at exit are > 0, so the promoter denominator promoDen > 0)
///   → on day 20 BOB alone buys option 0 (his is the only money in the market, p = 1, so his weight is 0
///   throughout) → option 0 wins → settlement → each party claims.
/// Expected values are computed from the whitepaper; only observed quantities come from the chain (the cash
/// received by the two exits, and Markets' reserved quota before settlement).
contract SettlementGwZeroTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B); // option 0: the winner, weight 0 throughout
    address constant DAVE = address(0xDA7E); // option 1: loser, exits in full on day 10
    address constant CAROL = address(0xCA401); // option 2: loser, exits in full on day 10
    address constant P1 = address(0x9201); // promoter; all three buys use it

    uint256 constant T0 = 1_700_000_000;
    uint256 constant X = 1_000e18;

    uint40 START;
    uint40 END;
    uint256 mid;
    uint32 pid1;
    uint256 exitCashDave;
    uint256 exitCashCarol;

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

        vm.warp(T0 + 1 hours);
        vm.prank(DAVE);
        markets.buyIn(mid, 1, X, P1, PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(mid, 2, X, P1, PayIn.STABLE);

        vm.warp(T0 + 10 days);
        uint256 d0 = stable.balanceOf(DAVE);
        vm.prank(DAVE);
        markets.exit(mid, 1, pid1, X, 0, PayOut(false, false));
        exitCashDave = stable.balanceOf(DAVE) - d0;
        uint256 c0 = stable.balanceOf(CAROL);
        vm.prank(CAROL);
        markets.exit(mid, 2, pid1, X, 0, PayOut(false, false));
        exitCashCarol = stable.balanceOf(CAROL) - c0;

        vm.warp(T0 + 20 days);
        vm.prank(BOB);
        markets.buyIn(mid, 0, X, P1, PayIn.STABLE);
    }

    // ───── Expected values (whitepaper) ─────

    /// WP Ch.2: total fund pool = remaining principal + penalty pool = BOB's X + the penalties left by the two exits;
    /// profit pool = total fund pool − winners' principal = the penalties
    function _profit() internal view returns (uint256) {
        return (X - exitCashDave) + (X - exitCashCarol);
    }

    function _fee() internal view returns (uint256) {
        return (_profit() * 15) / 100; // WP Ch.2: 15%
    }

    function _dist() internal view returns (uint256) {
        return _profit() - _fee(); // WP Ch.2
    }

    function _cF() internal view returns (uint256) {
        return (_fee() * 40) / 100; // WP Ch.2: creator 40%
    }

    function _Hf() internal view returns (uint256) {
        return (_fee() * 10) / 100; // WP Ch.7: promoter 10%
    }

    // ───── Path ─────

    function _lockAndFinalize() internal {
        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        outcome.report(mid, 0, PayIn.STABLE);
        vm.warp(uint256(END) + 14 hours);
        markets.finalizeOption(mid, 0);
        markets.finalizeOption(mid, 1);
        markets.finalizeOption(mid, 2);
    }

    function _claim(address who, uint8 kind, uint256 a, uint256 b)
        internal
        returns (uint256 gotStable, uint256 gotUnrig)
    {
        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(kind, mid, a, b);
        uint256 s0 = stable.balanceOf(who);
        uint256 u0 = unrig.balanceOf(who);
        vm.prank(who);
        settlement.claim(items, PayOut(false, false));
        gotStable = stable.balanceOf(who) - s0;
        gotUnrig = unrig.balanceOf(who) - u0;
    }

    // ───── Preconditions: the fixture is not degenerate (these do not catch defects) ─────

    function test_fixture_is_the_gw_zero_case() public {
        assertTrue(
            exitCashDave > 0 && exitCashDave < X,
            "precondition: DAVE exits first with CAROL's money still opposite, so he pays a penalty (the profit pool)"
        );
        // CAROL exits last: no principal is left on the other side, so B = 0 in the penalty B·ln(M/(M−h)) and she gets
        // everything back; the weight she accrued is still frozen (efroz)
        assertEq(exitCashCarol, X, "precondition: CAROL exits last with no principal opposite and pays no penalty");
        assertTrue(
            unrig.heldOf(address(markets)) > 0,
            "precondition: Markets holds a reservation before settlement (for the penalties and BOB's bucket)"
        );
        _lockAndFinalize();
        assertEq(
            markets.optionView(mid, 0).profitWeightTotal, 0, "precondition: option 0 (the winner) has total weight 0"
        );
        assertTrue(
            markets.marketView(mid).efroz > 0, "precondition: the two exits have frozen weight, so promoDen is not 0"
        );
        assertEq(
            markets.marketView(mid).promoNum,
            markets.marketView(mid).promoDen,
            "precondition: all three buys use P1, so the promoter weight ratio is 1"
        );
        assertTrue(
            _fee() > 0 && _Hf() > 0 && _dist() > 0,
            "precondition: protocol fee, promoter fee and distributable profit are all nonzero"
        );
    }

    // ───── Promoter share: Hf is 10% in the Gw == 0 sub-branch too ─────

    /// Hf on the settlement record is exactly ⌊fee × 10%⌋ (set once in `Settlement._computeOption`; the sub-branch does
    /// not recompute it), and Hu is 0 (nothing minted).
    /// fee is computed from the cash received by the two exits (see `_fee`), so it cannot be an integer literal.
    function test_gw_zero_record_Hf_is_ten_percent_of_the_fee() public {
        _lockAndFinalize();
        settlement.settle(mid);
        (SettleRecord memory r,,) = settlement.record(mid);
        assertEq(uint256(r.mode), 1, "precondition: OPTION (Gw == 0 sub-branch)");
        assertEq(r.Gw, 0, "precondition: Gw == 0");
        assertEq(r.Hf, (_fee() * 10) / 100, unicode"Hf = ⌊fee × 10%⌋");
        assertTrue(r.Hf * 10 <= _fee() && _fee() < (r.Hf + 1) * 10, "Hf is 10% of the protocol fee");
        assertEq(r.Hu, 0, "Hu = 0 (nothing minted)");
    }

    // ───── Settlement record ─────

    function test_still_an_option_settlement_not_zero_winner() public {
        _lockAndFinalize();
        settlement.settle(mid);
        (SettleRecord memory r,,) = settlement.record(mid);
        assertEq(
            uint256(r.mode),
            1,
            "mode is OPTION: the winning option has principal, so the fee is on the profit pool (not total fund pool)"
        );
        assertEq(r.Gw, 0, "Gw == 0");
    }

    function test_record_mints_nothing() public {
        _lockAndFinalize();
        settlement.settle(mid);
        (SettleRecord memory r,,) = settlement.record(mid);
        assertEq(
            r.uB + r.uC + r.Hu + r.D,
            0,
            "uB, uC, Hu, D all 0: no $UNRIG for traders, creator or promoter; distributable profit not split by weight"
        );
    }

    function test_settled_event_mint_is_zero() public {
        _lockAndFinalize();
        vm.recordLogs();
        settlement.settle(mid);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("Settled(uint256,uint8,uint8,uint8,uint40,uint256,uint256,uint256,uint256,uint256)");
        uint256 seen;
        uint256 mint = type(uint256).max;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == sig && logs[i].emitter == address(settlement)) {
                seen++;
                (,,,,,, mint,,) = abi.decode(
                    logs[i].data, (uint8, uint8, uint8, uint40, uint256, uint256, uint256, uint256, uint256)
                );
            }
        }
        assertEq(seen, 1, "exactly one Settled");
        assertEq(mint, 0, "Settled.mint == 0");
    }

    // ───── $UNRIG: nothing minted, reservation released in full ─────

    function test_no_unrig_minted() public {
        _lockAndFinalize();
        uint256 m0 = unrig.minted();
        uint256 s0 = unrig.totalSupply();
        settlement.settle(mid);
        assertEq(
            unrig.minted() - m0 + (unrig.totalSupply() - s0),
            0,
            "minted and totalSupply both unchanged: not a single $UNRIG minted"
        );
    }

    function test_reservation_released_back_to_the_available_pool() public {
        _lockAndFinalize();
        uint256 held0 = unrig.heldOf(address(markets));
        uint256 avail0 = unrig.available();
        settlement.settle(mid);
        assertEq(unrig.heldOf(address(markets)), 0, "Markets' reservation is back to zero");
        assertEq(unrig.available() - avail0, held0, "the whole reservation returns to the global available quota");
    }

    // ───── Protocol fee as usual, profit to the treasury ─────

    function test_fee_split_as_usual_and_profit_to_treasury() public {
        _lockAndFinalize();
        uint256 s0 = stable.balanceOf(address(staking));
        uint256 t0 = stable.balanceOf(TREASURY);
        uint256 m0 = stable.balanceOf(TEAM);
        settlement.settle(mid);
        uint256 f = _fee();
        assertEq(stable.balanceOf(address(staking)) - s0, (f * 40) / 100, "staking pool 40%");
        assertEq(stable.balanceOf(TEAM), m0, "the team gets no share of the protocol fee");
        assertEq(
            stable.balanceOf(TREASURY) - t0, (f * 20) / 100 + _dist(), "treasury 20% + the profit left after the fee"
        );
    }

    // ───── Claims ─────

    function test_winner_gets_principal_only() public {
        _lockAndFinalize();
        settlement.settle(mid);
        (uint256 got, uint256 gotUnrig) = _claim(BOB, uint8(ItemKind.POSITION), 0, pid1);
        assertEq(got, X, "winner gets the principal back");
        assertEq(gotUnrig, 0, "winner gets no $UNRIG");
    }

    function test_creator_gets_fee_share_and_no_unrig() public {
        _lockAndFinalize();
        settlement.settle(mid);
        (uint256 got, uint256 gotUnrig) = _claim(CREATOR, uint8(ItemKind.CREATOR_FEE), 0, 0);
        // WP Ch.7: promoter weight ratio is 1, so the creator's reduction ⌈Hf · num / den⌉ = Hf
        assertEq(got, _cF() - _Hf(), "creator gets 40% minus the promoter's 10%");
        assertEq(gotUnrig, 0, "creator gets no $UNRIG");
    }

    /// Promoter: the 10% of the protocol fee is split by promoter weight as usual (one share for each exit's frozen
    /// promoter weight); Hu is 0, pUnrig is 0, and there is no division by zero
    function test_promoter_gets_fee_share_and_no_unrig() public {
        _lockAndFinalize();
        settlement.settle(mid);
        (uint256 g1, uint256 u1) = _claim(P1, uint8(ItemKind.REFERRAL), 1, 0);
        (uint256 g2, uint256 u2) = _claim(P1, uint8(ItemKind.REFERRAL), 2, 0);
        uint256 h = _Hf();
        assertTrue(g1 > 0 && g2 > 0, "the promoter items on both losing options pay out protocol fee");
        assertTrue(g1 + g2 <= h && g1 + g2 + 2 >= h, "total = Hf (each item rounds down, at most 1 wei short)");
        assertEq(u1 + u2, 0, "promoter gets no $UNRIG");
    }

    /// After all claims: the $UNRIG pool never held anything; the stable pool holds only rounding dust
    function test_nothing_left_but_dust() public {
        _lockAndFinalize();
        settlement.settle(mid);
        _claim(BOB, uint8(ItemKind.POSITION), 0, pid1);
        _claim(CREATOR, uint8(ItemKind.CREATOR_FEE), 0, 0);
        _claim(P1, uint8(ItemKind.REFERRAL), 1, 0);
        _claim(P1, uint8(ItemKind.REFERRAL), 2, 0);
        _claim(CREATOR, uint8(ItemKind.CREATOR_BOND), 0, 0); // the creator's only bond, from creation
        assertEq(unrig.balanceOf(address(markets)), 0, "Markets holds no $UNRIG");
        uint256 f = _fee();
        uint256 three = (f * 40) / 100 + (f * 20) / 100 + (f * 40) / 100;
        assertTrue(
            stable.balanceOf(address(markets)) <= (f - three) + 2,
            "stable left is only rounding dust from the three fee shares and two promoter items"
        );
    }
}
