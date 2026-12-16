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
    Status
} from "../../src/interfaces/UnrigTypes.sol";
import {Entitlement} from "../../src/interfaces/LensTypes.sol";

/// Bond claims are split into two items: BOND pays only the separately posted bonds (BOND_HOLDER), CREATOR_BOND
/// pays only the creator's bond.
///
/// Fixture (real path, no stubs): the creator also posted a challenge bond in their own market:
///   E+1h the creator reports option 0 (binding the 100 paid at creation); E+2h ANYONE challenges with option 1
///   (pays 100); E+3h the creator challenges back to option 0 (pays 100); no further challenge within 12 hours,
///   so the result is locked locally on option 0.
/// So `bondEntries = 3`, pool 300; option 0 holds 2 shares (creator binding 1 + creator challenge 1).
/// Each of the creator's two items gets 300 × 1 / 2 = 150, together 300 = the whole pool; ANYONE backed the
/// wrong option and gets neither.
contract CreatorBondSplitTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant ANYONE = address(0x7A71);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant BUY = 1_000e18;
    uint256 constant BOND = 100e18; // 100 per bond (WP Ch.3)
    uint256 constant SHARE = 150e18; // 300 × 1 / 2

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

        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        outcome.report(mid, 0, PayIn.STABLE);
        vm.warp(uint256(END) + 2 hours);
        vm.prank(ANYONE);
        outcome.challenge(mid, 1, PayIn.STABLE);
        vm.warp(uint256(END) + 3 hours);
        vm.prank(CREATOR);
        outcome.challenge(mid, 0, PayIn.STABLE);
        vm.warp(uint256(END) + 15 hours + 1);
    }

    function _one(uint8 kind) internal view returns (ClaimItem[] memory items) {
        items = new ClaimItem[](1);
        items[0] = ClaimItem(kind, mid, 0, 0);
    }

    /// Claims one item without stopping on a revert; only measures the money received
    function _claimCash(address who, uint8 kind) internal returns (bool ok, uint256 got) {
        uint256 b0 = stable.balanceOf(who);
        vm.prank(who);
        (ok,) = address(settlement)
            .call(
                abi.encodeWithSignature(
                    "claim((uint8,uint256,uint256,uint256)[],(bool,bool))", _one(kind), PayOut(false, false)
                )
            );
        got = stable.balanceOf(who) - b0;
    }

    function _previewOne(address who, uint8 kind) internal view returns (ItemResult memory r) {
        (ItemResult[] memory res,,) = settlement.previewClaim(who, _one(kind), PayOut(false, false));
        r = res[0];
    }

    // ===== Preconditions (these do not catch the defect) =====

    function test_premise_locked_on_the_creator_option() public view {
        (uint8 st, uint8 result,,) = outcome.resolution(mid);
        assertEq(uint256(st), uint256(uint8(Status.LOCKED)), "precondition: locked");
        assertEq(uint256(result), 0, "precondition: locked on option 0, the creator's report");
    }

    function test_premise_creator_really_posted_an_extra_bond() public view {
        assertEq(
            markets.bondHead(mid, CREATOR).userBondTotal, 1, "precondition: the creator posted 1 extra challenge bond"
        );
        assertTrue(markets.bondHead(mid, CREATOR).creatorBondBound, "precondition: the creator's 100 is bound");
        assertEq(markets.bondHead(mid, CREATOR).bondEntries, 3, "precondition: 3 entries in the pool = 300");
        assertEq(markets.bondOption(mid, CREATOR, 0).bondShares, 2, "precondition: 2 shares on option 0");
    }

    // ===== Read side: the two shares are reported separately =====

    function test_entitlement_gives_the_two_shares_apart() public view {
        Entitlement memory en = settlement.entitlementOf(mid, CREATOR);
        assertEq(en.bondPart, SHARE, "bondPart = the separately posted share");
        assertEq(en.creatorBondPart, SHARE, "creatorBondPart = the creator's share");
    }

    function test_preview_each_item_pays_its_own_share() public view {
        ItemResult memory a = _previewOne(CREATOR, uint8(ItemKind.BOND));
        ItemResult memory b = _previewOne(CREATOR, uint8(ItemKind.CREATOR_BOND));
        assertEq(uint256(a.status), uint256(uint8(ItemStatus.PAID)), "BOND item claimable");
        assertEq(a.stableAmt, SHARE, "BOND item holds only the separately posted share");
        assertEq(uint256(b.status), uint256(uint8(ItemStatus.PAID)), "CREATOR_BOND item claimable");
        assertEq(b.stableAmt, SHARE, "CREATOR_BOND item holds only the creator's share");
    }

    // ===== Execution side: claimed in two calls, independent of each other =====

    function test_bond_first_then_creator_bond() public {
        (bool ok1, uint256 g1) = _claimCash(CREATOR, uint8(ItemKind.BOND));
        assertTrue(ok1, "BOND claimed");
        assertEq(g1, SHARE, "BOND pays only the separately posted share");
        assertEq(uint256(settlement.claimedOf(mid, CREATOR)), 2, "only flag 2 set");
        assertEq(
            uint256(_previewOne(CREATOR, uint8(ItemKind.CREATOR_BOND)).status),
            uint256(uint8(ItemStatus.PAID)),
            "after claiming BOND, CREATOR_BOND is still claimable"
        );
        (bool ok2, uint256 g2) = _claimCash(CREATOR, uint8(ItemKind.CREATOR_BOND));
        assertTrue(ok2, "CREATOR_BOND claimed");
        assertEq(g2, SHARE, "CREATOR_BOND pays only the creator's share");
        assertEq(uint256(settlement.claimedOf(mid, CREATOR)), 2 | 8, "flags 2 and 8 both set");
        assertEq(g1 + g2, 3 * BOND, "both items together = the whole pool");
    }

    function test_creator_bond_first_then_bond() public {
        (, uint256 g2) = _claimCash(CREATOR, uint8(ItemKind.CREATOR_BOND));
        assertEq(g2, SHARE, "CREATOR_BOND first: pays only the creator's share");
        assertEq(uint256(settlement.claimedOf(mid, CREATOR)), 8, "only flag 8 set");
        (, uint256 g1) = _claimCash(CREATOR, uint8(ItemKind.BOND));
        assertEq(g1, SHARE, "then BOND: pays only the separately posted share");
    }

    function test_each_item_is_claimed_once() public {
        _claimCash(CREATOR, uint8(ItemKind.BOND));
        _claimCash(CREATOR, uint8(ItemKind.CREATOR_BOND));
        assertEq(
            uint256(_previewOne(CREATOR, uint8(ItemKind.BOND)).status),
            uint256(uint8(ItemStatus.ALREADY_CLAIMED)),
            "BOND already claimed"
        );
        assertEq(
            uint256(_previewOne(CREATOR, uint8(ItemKind.CREATOR_BOND)).status),
            uint256(uint8(ItemStatus.ALREADY_CLAIMED)),
            "CREATOR_BOND already claimed"
        );
        (bool okA, uint256 gA) = _claimCash(CREATOR, uint8(ItemKind.BOND));
        (bool okB, uint256 gB) = _claimCash(CREATOR, uint8(ItemKind.CREATOR_BOND));
        assertFalse(okA || okB, "both re-claims revert");
        assertEq(gA + gB, 0, "not a single wei overpaid");
    }

    function test_both_items_in_one_batch() public {
        ClaimItem[] memory items = new ClaimItem[](2);
        items[0] = ClaimItem(uint8(ItemKind.BOND), mid, 0, 0);
        items[1] = ClaimItem(uint8(ItemKind.CREATOR_BOND), mid, 0, 0);
        uint256 b0 = stable.balanceOf(CREATOR);
        vm.prank(CREATOR);
        (, Receipt memory rc) = settlement.claim(items, PayOut(false, false));
        assertEq(rc.stableTotal, 2 * SHARE, "both items in one batch");
        assertEq(stable.balanceOf(CREATOR) - b0, 2 * SHARE, "received = both items together");
    }

    /// After both items are claimed, the bond pool has paid out exactly the whole pool (no more, no less)
    function test_bond_pool_paid_exactly_once() public {
        _claimCash(CREATOR, uint8(ItemKind.BOND));
        _claimCash(CREATOR, uint8(ItemKind.CREATOR_BOND));
        _claimCash(ANYONE, uint8(ItemKind.BOND));
        _claimCash(ANYONE, uint8(ItemKind.CREATOR_BOND));
        assertEq(uint256(markets.marketView(mid).bondPaid), 3 * BOND, "bond pool paid out = 300");
    }

    /// Challenger on the wrong side: nothing owed on either item; not being the creator, it is never owed
    /// CREATOR_BOND
    function test_wrong_side_challenger_gets_nothing() public {
        assertEq(
            uint256(_previewOne(ANYONE, uint8(ItemKind.BOND)).status),
            uint256(uint8(ItemStatus.NOTHING_OWED)),
            "wrong-side BOND: nothing owed"
        );
        assertEq(
            uint256(_previewOne(ANYONE, uint8(ItemKind.CREATOR_BOND)).status),
            uint256(uint8(ItemStatus.NOTHING_OWED)),
            "non-creator CREATOR_BOND: nothing owed"
        );
        (bool ok, uint256 got) = _claimCash(ANYONE, uint8(ItemKind.CREATOR_BOND));
        assertFalse(ok, "non-creator claiming CREATOR_BOND reverts");
        assertEq(got, 0, "not a single wei moved");
    }
}
