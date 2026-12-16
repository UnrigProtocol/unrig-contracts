// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {
    PayIn,
    PayOut,
    ClaimItem,
    ItemKind,
    ItemResult,
    ItemStatus,
    Receipt,
    PreviewBlock,
    BlockReason,
    Status,
    Mode,
    Source,
    SettleRecord,
    SettleInputs
} from "../../src/interfaces/UnrigTypes.sol";

/// Nobody holds a bond share on the winning option: the `if (cnt == 0) return;` in `Settlement._entitledBond`.
///
/// WP Ch.4, "Bond Pool Settlement Rules"; WP Ch.8, "Economic Consequences of Void"
/// (last sentence): when nobody backed this result locally, the whole bond pool goes to the Protocol Treasury and
/// nobody gets a share. That is, `cnt = c.bondSharesKey`; `cnt == 0 → all zero`.
/// Views never revert because each divisor is checked for zero before use
/// (`Gw == 0`, `promoDen == 0`, `cnt == 0`).
///
/// As soon as anyone reports (creator binding / backup report / closing challenge), the winning key holds at least
/// one share.
///
/// How this file produces `cnt == 0` (the real path, no stubs):
/// nobody does any local reporting, so the result is locked through UMA.
///   The creator's 100 paid at market creation only goes into `bondEntries`; `creatorBondBound` stays false
///   (`Markets.registerMarket` never sets it);
///   no report ⟹ no `depositBond`, no `bindCreatorBond` ⟹ every option's `bondShares` is 0;
///   from E+48h to E+120h anyone can call `initiateUma` (no bond goes into the market's bond pool),
///   and once OOv3 resolves it true, the `deliverUma` callback locks the result through UMA.
/// So `pool = 1·100` and `bondSharesKey = 0`: the whole pool goes to the Protocol Treasury and nobody can claim
/// it. This is the "nobody submitted any result" case of WP Ch.4, "Bond Pool Settlement Rules".
///
/// The assertions are deliberately a low-level staticcall plus bool/value checks, rather than letting a panic fail
/// the test: with that line removed, what fails is `assertTrue(ok, ...)` and `assertEq(sel, NothingToClaim)`,
/// not the test crashing.
contract PreviewBondZeroTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant ANYONE = address(0x7A71);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant BUY = 1_000e18;
    uint256 constant BOND = 100e18; // 100 per bond (WP Ch.3)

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
        fund(ANYONE);
        START = uint40(T0);
        END = uint40(T0 + 30 days);
        mid = createMarket(CREATOR, 0, START, END, 3);
        vm.prank(BOB);
        markets.buyIn(mid, 0, BUY, address(0), PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(mid, 1, 2 * BUY, address(0), PayIn.STABLE);
    }

    /// Nobody reports; option 0 is locked straight through UMA. `initiateUma` pays its own 0.1 WETH OOv3 bond.
    /// That is UMA's money, not the market's bond pool: `Markets.bondShares` does not gain a single share.
    function _lockByUmaWithoutAnyReport(uint8 option) internal {
        vm.warp(uint256(END) + 60 hours);
        vm.prank(ANYONE);
        outcome.initiateUma{value: MIN_BOND}(mid, option);
        (,,, bytes32 id) = outcome.umaRequest(mid, option);
        oo.resolve(id, true);
    }

    function _bondItem() internal view returns (ClaimItem[] memory items) {
        items = new ClaimItem[](1);
        items[0] = ClaimItem(uint8(ItemKind.BOND), mid, 0, 0);
    }

    /// The creator's bond is its own item (CREATOR_BOND), through the same `_entitledBond` and the same `cnt == 0`
    function _creatorBondItem() internal view returns (ClaimItem[] memory items) {
        items = new ClaimItem[](1);
        items[0] = ClaimItem(uint8(ItemKind.CREATOR_BOND), mid, 0, 0);
    }

    /// Low-level staticcall to `previewClaim`: whether it reverts becomes a value we can assert on
    function _preview(address who, ClaimItem[] memory items)
        internal
        view
        returns (bool ok, ItemResult[] memory res, PreviewBlock[] memory blocks)
    {
        bytes memory ret;
        (ok, ret) = address(settlement)
            .staticcall(
                abi.encodeWithSignature(
                    "previewClaim(address,(uint8,uint256,uint256,uint256)[],(bool,bool))",
                    who,
                    items,
                    PayOut(false, false)
                )
            );
        if (ok) {
            (res,, blocks) = abi.decode(ret, (ItemResult[], Receipt, PreviewBlock[]));
        } else {
            // On revert, do not return empty arrays: they would make the downstream tests die on an
            // out-of-bounds panic. Return sentinels instead (status = 255, all three amounts = max,
            // none equal to any expected value in this file), so what fails is a value assertion.
            res = new ItemResult[](1);
            res[0].status = type(uint8).max;
            res[0].stableAmt = type(uint256).max;
            res[0].ethAmt = type(uint256).max;
            res[0].unrigAmt = type(uint256).max;
            blocks = new PreviewBlock[](1);
            blocks[0].reason = type(uint8).max;
        }
    }

    function _claimSel(address who, ClaimItem[] memory items) internal returns (bool ok, bytes4 sel) {
        bytes memory ret;
        vm.prank(who);
        (ok, ret) = address(settlement)
            .call(
                abi.encodeWithSignature(
                    "claim((uint8,uint256,uint256,uint256)[],(bool,bool))", items, PayOut(false, false)
                )
            );
        if (!ok && ret.length >= 4) {
            assembly { sel := mload(add(ret, 0x20)) }
        }
    }

    /// Triggers lazy settlement: BOB holds option 0, the winner, so this claim always pays
    function _settleNow() internal {
        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(uint8(ItemKind.POSITION), mid, 0, 0);
        vm.prank(BOB);
        settlement.claim(items, PayOut(false, false));
    }

    // ===== One assertion per test =====
    // `assertEq` stops at the first mismatch, so any assertions after it are never checked.
    // Every test that catches the defect therefore has exactly one assertion; a precondition test may hold several
    // only when they apply the same predicate to several quantities (preconditions do not catch the defect anyway).

    // ===== Preconditions (these do not catch the defect) =====

    /// Precondition: the market is LOCKED (otherwise every claim below would just be "too early").
    function test_premise_the_market_is_locked() public {
        _lockByUmaWithoutAnyReport(0);
        (uint8 st,,,) = outcome.resolution(mid);
        assertEq(uint256(st), uint256(uint8(Status.LOCKED)), "precondition: locked");
    }

    /// Precondition: option 0 won.
    function test_premise_the_winner_is_option_zero() public {
        _lockByUmaWithoutAnyReport(0);
        (, uint8 result,,) = outcome.resolution(mid);
        assertEq(uint256(result), 0, "precondition: option 0 won");
    }

    /// Precondition: the result came through UMA. This alone proves there was no local report.
    function test_premise_the_result_came_from_uma_so_nobody_reported() public {
        _lockByUmaWithoutAnyReport(0);
        (,, uint8 src,) = outcome.resolution(mid);
        assertEq(
            uint256(src), uint256(uint8(Source.UMA)), "precondition: result came through UMA (no local report at all)"
        );
    }

    /// Precondition: the bond pool is not empty (with an empty pool there is no division by zero to hit, and the
    /// tests below would be vacuous).
    function test_premise_the_bond_pool_is_not_empty() public {
        _lockByUmaWithoutAnyReport(0);
        assertEq(
            markets.settleInputs(mid, 0).bondEntries,
            1,
            "precondition: one entry in the pool (the creator's 100 paid at market creation)"
        );
    }

    /// Precondition: the winning option carries no bond share, `cnt == 0` (the case this file sets up).
    function test_premise_the_winning_option_carries_no_bond_share() public {
        _lockByUmaWithoutAnyReport(0);
        assertEq(
            markets.settleInputs(mid, 0).bondSharesW, 0, "precondition: no bond share on the winning option, cnt == 0"
        );
    }

    /// Precondition: the creator's bond was never bound to an option (`creatorBondBound == false`).
    function test_premise_the_creator_bond_was_never_bound_to_an_option() public {
        _lockByUmaWithoutAnyReport(0);
        assertFalse(
            markets.bondHead(mid, CREATOR).creatorBondBound, "precondition: creator bond never bound to an option"
        );
    }

    /// Precondition: key 0 holds zero shares.
    function test_premise_the_zero_key_has_no_shares() public {
        _lockByUmaWithoutAnyReport(0);
        assertEq(markets.bondOption(mid, CREATOR, 0).bondShares, 0, "precondition: key 0 holds 0 shares");
    }

    // ===== "Views never revert": unsettled path, computed on the fly =====
    //
    // Remove the `if (cnt == 0) return;` in `Settlement._entitledBond` and `(userBondShares · pool) / cnt`
    // is 0/0, so the staticcall comes back with a Panic. The tests below deliberately use a low-level staticcall
    // to get `ok`, then assert on values/status, so what fails is an assertion, not the test crashing.

    /// `previewClaim` must not revert when `cnt == 0`.
    function test_preview_does_not_revert_when_no_one_bonded_the_winner() public {
        _lockByUmaWithoutAnyReport(0);
        (bool ok,,) = _preview(CREATOR, _bondItem());
        assertTrue(ok, "previewClaim must not revert when cnt == 0");
    }

    /// Status is NOTHING_OWED (`cnt == 0 → all zero`; both amounts are 0, so no other status is set).
    function test_preview_reports_nothing_owed() public {
        _lockByUmaWithoutAnyReport(0);
        (, ItemResult[] memory res,) = _preview(CREATOR, _bondItem());
        assertEq(uint256(res[0].status), uint256(uint8(ItemStatus.NOTHING_OWED)), "status: nothing owed");
    }

    /// Stable amount is 0 (WP Ch.4, "Bond Pool Settlement Rules": nobody backed this result locally ⟹ the whole
    /// pool goes to the Protocol Treasury).
    function test_preview_gives_zero_stable() public {
        _lockByUmaWithoutAnyReport(0);
        (, ItemResult[] memory res,) = _preview(CREATOR, _bondItem());
        assertEq(res[0].stableAmt, 0, "stable amount is 0 (whole pool already went to the Protocol Treasury)");
    }

    /// ETH amount is 0.
    function test_preview_gives_zero_eth() public {
        _lockByUmaWithoutAnyReport(0);
        (, ItemResult[] memory res,) = _preview(CREATOR, _bondItem());
        assertEq(res[0].ethAmt, 0, "ETH amount is 0");
    }

    /// $UNRIG amount is 0.
    function test_preview_gives_zero_unrig() public {
        _lockByUmaWithoutAnyReport(0);
        (, ItemResult[] memory res,) = _preview(CREATOR, _bondItem());
        assertEq(res[0].unrigAmt, 0, "$UNRIG amount is 0");
    }

    /// Exactly one block reason.
    function test_preview_returns_exactly_one_block() public {
        _lockByUmaWithoutAnyReport(0);
        (,, PreviewBlock[] memory blocks) = _preview(CREATOR, _bondItem());
        assertEq(blocks.length, 1, "exactly one block reason");
    }

    /// That reason is NOTHING_TO_CLAIM (nothing in the batch is claimable).
    function test_the_block_reason_is_nothing_to_claim() public {
        _lockByUmaWithoutAnyReport(0);
        (,, PreviewBlock[] memory blocks) = _preview(CREATOR, _bondItem());
        assertEq(
            uint256(blocks[0].reason),
            uint256(uint8(BlockReason.NOTHING_TO_CLAIM)),
            "reason: nothing in the batch is claimable"
        );
    }

    // ===== Settled path: reads `rec[mid]` =====
    //
    // Not the same outer code path as the section above.

    /// Precondition: the market really has been settled.
    function test_premise_the_market_is_settled_after_the_first_claim() public {
        _lockByUmaWithoutAnyReport(0);
        _settleNow();
        (, bool settled,) = settlement.record(mid);
        assertTrue(settled, "precondition: already settled");
    }

    /// Precondition: settlement took the OPTION branch (the winner has principal).
    function test_premise_the_settlement_took_the_option_branch() public {
        _lockByUmaWithoutAnyReport(0);
        _settleNow();
        (SettleRecord memory r,,) = settlement.record(mid);
        assertEq(uint256(r.mode), uint256(uint8(Mode.OPTION)), "precondition: OPTION branch (winner has principal)");
    }

    /// Must not revert after settlement either.
    function test_preview_does_not_revert_after_settlement_either() public {
        _lockByUmaWithoutAnyReport(0);
        _settleNow();
        (bool ok,,) = _preview(BOB, _bondItem());
        assertTrue(ok, "must not revert after settlement either");
    }

    /// After settlement the status is still NOTHING_OWED.
    function test_preview_after_settlement_reports_nothing_owed() public {
        _lockByUmaWithoutAnyReport(0);
        _settleNow();
        (, ItemResult[] memory res,) = _preview(BOB, _bondItem());
        assertEq(uint256(res[0].status), uint256(uint8(ItemStatus.NOTHING_OWED)), "status: nothing owed");
    }

    /// After settlement the stable amount is still 0.
    function test_preview_after_settlement_gives_zero_stable() public {
        _lockByUmaWithoutAnyReport(0);
        _settleNow();
        (, ItemResult[] memory res,) = _preview(BOB, _bondItem());
        assertEq(res[0].stableAmt, 0, "stable amount is 0");
    }

    // ===== Execution side: stopped by `NothingToClaim`, not a division-by-zero panic =====

    /// Precondition: the creator really cannot claim (WP Ch.4, "Bond Pool Settlement Rules": the whole pool goes
    /// to the Protocol Treasury).
    function test_premise_the_creator_cannot_claim_the_bond() public {
        _lockByUmaWithoutAnyReport(0);
        (bool ok,) = _claimSel(CREATOR, _bondItem());
        assertFalse(ok, "creator cannot claim the bond (whole pool went to the Protocol Treasury)");
    }

    /// Catches the defect on the execution side of the `cnt == 0` check: the revert is `NothingToClaim()`, not
    /// `Panic(0x12)`. With that line removed the selector becomes `0x4e487b71` and this test fails on the
    /// equality assertion.
    function test_claiming_the_bond_is_stopped_by_NothingToClaim_not_a_panic() public {
        _lockByUmaWithoutAnyReport(0);
        (, bytes4 sel) = _claimSel(CREATOR, _bondItem());
        assertEq(bytes32(sel), bytes32(bytes4(keccak256("NothingToClaim()"))), "stopped by NothingToClaim");
    }

    /// Precondition: the trader cannot claim either.
    function test_premise_the_trader_cannot_claim_the_bond_either() public {
        _lockByUmaWithoutAnyReport(0);
        (bool ok2,) = _claimSel(BOB, _bondItem());
        assertFalse(ok2, "trader cannot claim either");
    }

    /// The CREATOR_BOND item: preview must not revert when `cnt == 0` either.
    function test_creator_bond_item_preview_does_not_revert() public {
        _lockByUmaWithoutAnyReport(0);
        (bool ok,,) = _preview(CREATOR, _creatorBondItem());
        assertTrue(ok, "CREATOR_BOND item: previewClaim must not revert when cnt == 0 either");
    }

    /// The CREATOR_BOND item: status is also NOTHING_OWED.
    function test_creator_bond_item_preview_reports_nothing_owed() public {
        _lockByUmaWithoutAnyReport(0);
        (, ItemResult[] memory res,) = _preview(CREATOR, _creatorBondItem());
        assertEq(uint256(res[0].status), uint256(uint8(ItemStatus.NOTHING_OWED)), "CREATOR_BOND item: nothing owed");
    }

    /// The CREATOR_BOND item: the execution side is also stopped by `NothingToClaim()`, not a division-by-zero
    /// panic.
    function test_claiming_the_creator_bond_item_is_stopped_by_NothingToClaim() public {
        _lockByUmaWithoutAnyReport(0);
        (, bytes4 sel) = _claimSel(CREATOR, _creatorBondItem());
        assertEq(
            bytes32(sel), bytes32(bytes4(keccak256("NothingToClaim()"))), "CREATOR_BOND item: stopped by NothingToClaim"
        );
    }

    /// A different caller hits the same error (so it is not a branch specific to one address).
    function test_the_trader_is_stopped_by_the_same_named_error() public {
        _lockByUmaWithoutAnyReport(0);
        (, bytes4 sel2) = _claimSel(BOB, _bondItem());
        assertEq(bytes32(sel2), bytes32(bytes4(keccak256("NothingToClaim()"))), "same custom error");
    }

    // ===== Positive control =====
    //
    // Without this section, all the tests above would also pass if nobody could claim anything; they could not
    // tell "the rule is right" from "the whole path is dead".

    /// A backup reporter reports option 1 at E+20h (really paying 100); after the lock, `cnt == 1`
    function _bondedWinnerFixture() internal {
        vm.warp(uint256(END) + 20 hours);
        vm.prank(ANYONE);
        outcome.report(mid, 1, PayIn.STABLE);
        vm.warp(uint256(END) + 20 hours + 12 hours + 1);
    }

    /// Precondition: this market is locked.
    function test_premise_the_positive_control_market_is_locked() public {
        _bondedWinnerFixture();
        (uint8 st,,,) = outcome.resolution(mid);
        assertEq(uint256(st), uint256(uint8(Status.LOCKED)), "precondition: locked");
    }

    /// Precondition: option 1 won (the one someone bonded).
    function test_premise_the_positive_control_winner_is_option_one() public {
        _bondedWinnerFixture();
        (, uint8 result,,) = outcome.resolution(mid);
        assertEq(uint256(result), 1, "precondition: option 1 won");
    }

    /// Precondition: here `cnt == 1`, not 0.
    function test_premise_the_positive_control_has_one_bond_share() public {
        _bondedWinnerFixture();
        assertEq(markets.settleInputs(mid, 1).bondSharesW, 1, "precondition: cnt == 1 here, not 0");
    }

    /// Precondition: two entries in the pool (creator 100 + reporter 100).
    function test_premise_the_positive_control_pool_has_two_entries() public {
        _bondedWinnerFixture();
        assertEq(
            markets.settleInputs(mid, 1).bondEntries,
            2,
            "precondition: two entries in the pool (creator 100 + reporter 100)"
        );
    }

    /// Positive control: the sole share holder takes the whole pool (`⌊1·(2·100)/1⌋ = 200`;
    /// WP Ch.4, "Bond Pool Settlement Rules").
    function test_positive_control_a_bonded_winner_still_gets_paid() public {
        _bondedWinnerFixture();
        uint256 b0 = stable.balanceOf(ANYONE);
        vm.prank(ANYONE);
        settlement.claim(_bondItem(), PayOut(false, false));
        assertEq(
            stable.balanceOf(ANYONE) - b0,
            200e18, // = 2 entries × 100
            unicode"sole share holder takes the whole pool ⌊1·(2·100)/1⌋ = 200"
        );
    }
}
