// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {AuditBase} from "../audit/measure-twice-2026-12/AuditBase.sol";
import {Vm} from "../base/Vm.sol";
import {PayIn, Receipt, ItemKind, Role, SettleRecord} from "../../src/interfaces/UnrigTypes.sol";

/// Protocol fee 15%: literal-value regression.
///
/// Real deployment (the 13 contracts of `Live`). Each of three cases pins one hand-computed number instead of going
/// through the formula: normal settlement, zero winners, with a promoter.
/// Every claim runs `previewClaim` before `claim` and compares field by field (`AuditBase._claimChecked`).
/// At settlement, the amounts credited to the Protocol Treasury, the staking pool and the zero-winner remainder are
/// read from `Paid` events by role and asserted separately.
///
/// Split of the protocol fee: creator 40%, staking pool 40%, Protocol Treasury 20%; with a promoter, the promoter
/// gets 10%, taken out of the creator's share.
/// Mutation check: changing only the 15 in `(profit * 15) / 100` in `Settlement._computeOption` to 10 fails the
/// normal-settlement and promoter tests; changing only the 15 in `(c.gross * 15) / 100` in
/// `Settlement._computeZeroWinner` to 10 fails the zero-winner test.
contract OptionFeeRateTest is AuditBase {
    bytes32 constant PAID = keccak256("Paid(uint256,address,uint8,address,uint256)");

    function setUp() public {
        _boot();
    }

    /// Settles once and returns the amounts credited to the STAKING, TREASURY and ZERO_WINNER_REST roles in the
    /// `Paid` events (same market)
    function _settle(uint256 mid) internal returns (uint256 stake, uint256 treasury, uint256 zwRest) {
        vm.recordLogs();
        settlement.settle(mid);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics.length < 2 || logs[i].topics[0] != PAID) continue;
            if (uint256(logs[i].topics[1]) != mid) continue;
            (uint8 role,, uint256 amount) = abi.decode(logs[i].data, (uint8, address, uint256));
            if (role == uint8(Role.STAKING)) stake += amount;
            else if (role == uint8(Role.TREASURY)) treasury += amount;
            else if (role == uint8(Role.ZERO_WINNER_REST)) zwRest += amount;
        }
    }

    function _mode(uint256 mid) internal view returns (uint256) {
        (SettleRecord memory r,,) = settlement.record(mid);
        return r.mode;
    }

    /// Normal settlement: BOB buys option 0 for 1000, CAROL buys option 1 for 1000, the creator reports option 0.
    /// Profit pool = 2000 − 1000 = 1000; protocol fee 15% = 150: staking pool 60, Protocol Treasury 30, creator 60;
    /// BOB gets 1000 + 850.
    function test_option_fee_is_15_percent_of_profit() public {
        uint256 mid = createMarket(CREATOR, 0, START, END, 3);
        vm.warp(T0 + 1 hours);
        _buy(BOB, mid, 0, X, address(0));
        _buy(CAROL, mid, 1, X, address(0));
        _lockByCreator(mid, 0);
        markets.finalizeOption(mid, 0);
        markets.finalizeOption(mid, 1);
        (uint256 stake, uint256 treasury, uint256 zwRest) = _settle(mid);
        assertEq(_mode(mid), 1, "precondition: OPTION");
        assertEq(stake, 60e18, unicode"staking pool = 150 × 40% = 60");
        assertEq(treasury, 30e18, unicode"Protocol Treasury = 150 × 20% = 30");
        assertEq(zwRest, 0, "OPTION has no zero-winner remainder");
        Receipt memory rc = _claimChecked(CREATOR, _one(ItemKind.CREATOR_FEE, mid, 0, 0));
        assertEq(rc.stableTotal, 60e18, unicode"creator = 150 × 40% = 60");
        rc = _claimChecked(BOB, _one(ItemKind.POSITION, mid, 0, 0));
        assertEq(rc.stableTotal, 1_850e18, unicode"BOB = principal 1000 + distributable (1000 − 150) = 1850");
    }

    /// Zero winners: the same two buys; the creator reports option 2, which nobody bought. The protocol fee is taken
    /// on the total fund pool: 2000 × 15% = 300: staking pool 120, Protocol Treasury 60, creator 120; the remainder
    /// 2000 − 300 = 1700 goes to the Protocol Treasury.
    /// Protocol Treasury total 1700 + 60 = 1760, 88% of the total fund pool.
    /// The 1760 covers only this market's protocol fee and remainder at settlement; it excludes the 50 creation fee
    /// paid when the market was created, and the bond pool.
    function test_zero_winner_fee_is_15_percent_of_gross() public {
        uint256 mid = createMarket(CREATOR, 0, START, END, 3);
        vm.warp(T0 + 1 hours);
        _buy(BOB, mid, 0, X, address(0));
        _buy(CAROL, mid, 1, X, address(0));
        _lockByCreator(mid, 2);
        markets.finalizeOption(mid, 0);
        markets.finalizeOption(mid, 1);
        (uint256 stake, uint256 treasury, uint256 zwRest) = _settle(mid);
        assertEq(_mode(mid), 2, "precondition: ZERO_WINNER");
        assertEq(stake, 120e18, unicode"staking pool = 300 × 40% = 120 (6% of the pool)");
        assertEq(treasury, 60e18, unicode"Protocol Treasury's protocol-fee share = 300 × 20% = 60");
        assertEq(zwRest, 1_700e18, unicode"remainder = 2000 − 300 = 1700 (85% of the pool), to the Protocol Treasury");
        assertEq(zwRest + treasury, 1_760e18, "Protocol Treasury total 1760 = 88% of the pool");
        Receipt memory rc = _claimChecked(CREATOR, _one(ItemKind.CREATOR_FEE, mid, 0, 0));
        assertEq(rc.stableTotal, 120e18, unicode"creator = 300 × 40% = 120 (6% of the pool)");
    }

    /// With a promoter: both buys are under PROMO (promoter weight ratio = 1), so on each option the promoter weight
    /// is 1/2 of the whole market.
    /// Protocol fee 150, Hf = 150 × 10% = 15: the promoter gets ⌊15/2⌋ = 7.5 per option, 15 over the two options;
    /// creator = cF 60 − ⌈Hf × 1⌉ = 45 (down to 30% of the protocol fee). Staking pool 60 and Protocol Treasury 30
    /// are unaffected by the promoter.
    function test_promoter_takes_10_percent_from_the_creator_share() public {
        vm.prank(PROMO);
        admin.registerPromoter();
        uint256 mid = createMarket(CREATOR, 0, START, END, 3);
        vm.warp(T0 + 1 hours);
        _buy(BOB, mid, 0, X, PROMO);
        _buy(CAROL, mid, 1, X, PROMO);
        _lockByCreator(mid, 0);
        markets.finalizeOption(mid, 0);
        markets.finalizeOption(mid, 1);
        (uint256 stake, uint256 treasury,) = _settle(mid);
        assertEq(stake, 60e18, "staking pool 60, unaffected by the promoter");
        assertEq(treasury, 30e18, "Protocol Treasury 30, unaffected by the promoter");
        Receipt memory rc = _claimChecked(PROMO, _one(ItemKind.REFERRAL, mid, 0, 0));
        assertEq(rc.stableTotal, 7.5e18, unicode"promoter, option 0 = ⌊15 / 2⌋ = 7.5");
        rc = _claimChecked(PROMO, _one(ItemKind.REFERRAL, mid, 1, 0));
        assertEq(rc.stableTotal, 7.5e18, unicode"promoter, option 1 = ⌊15 / 2⌋ = 7.5");
        rc = _claimChecked(CREATOR, _one(ItemKind.CREATOR_FEE, mid, 0, 0));
        assertEq(rc.stableTotal, 45e18, unicode"creator = 60 − 15 = 45 (30% of the protocol fee)");
    }
}
