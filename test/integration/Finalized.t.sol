// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {
    PayIn,
    PayOut,
    ClaimItem,
    ItemKind,
    Status,
    InputKind,
    ItemResult,
    ItemStatus,
    PreviewBlock,
    BlockReason
} from "../../src/interfaces/UnrigTypes.sol";

/// The three ends of the single `finalizedReady` bool.
///
/// Markets defines it (`finalizedCount == usedCount`), Settlement uses it as the only gate on promoter and creator
/// claims, and the views expose it to the frontend. Get the definition wrong in one place and funds get stuck:
/// written as `== n`, a single option that nobody ever bought into means `finalizedCount` never reaches `n`, and
/// the promoter and creator fees are stuck in the contract forever.
///
/// So this file must explicitly set up the state "some option was never bought into"; otherwise `== n` and
/// `== usedCount` look identical in the test, and the test would pass either way.
///
/// This file runs on the real path (`test/base/Live.sol`, all 13 contracts real, no stubs). The result is
/// resolved by the creator reporting locally within 12 hours with no challenge, a path driven purely by time.
contract FinalizedTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant PROMO = address(0x9201);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant BUY = 1_000e18;

    uint40 START;
    uint40 END;

    /// Four-option markets where only options 0 and 1 are ever bought into (nobody touches 2 or 3)
    uint256 midPromo; // with a promoter
    uint256 midPlain; // no promoter

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        fund(BOB);
        fund(CAROL);

        // The promoter registers itself
        vm.prank(PROMO);
        admin.registerPromoter();
        assertEq(uint256(admin.promoterId(PROMO)), 1, "promoterId is 1");

        START = uint40(T0);
        END = uint40(T0 + 30 days);
        midPromo = createMarket(CREATOR, 0, START, END, 4);
        midPlain = createMarket(CREATOR, 0, START, END, 4);

        vm.warp(T0 + 1 hours);
        vm.prank(BOB);
        markets.buyIn(midPromo, 0, BUY, PROMO, PayIn.STABLE); // with a referral ID
        vm.prank(CAROL);
        markets.buyIn(midPromo, 1, BUY, address(0), PayIn.STABLE);

        vm.prank(BOB);
        markets.buyIn(midPlain, 0, BUY, address(0), PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(midPlain, 1, BUY, address(0), PayIn.STABLE);

        // Precondition: only two of the four options were bought into
        assertEq(uint256(markets.marketView(midPromo).usedCount), 2, "only two options used");
        assertEq(uint256(markets.marketView(midPromo).n), 4, "but four options in total");
        assertTrue(_hasPromo(midPromo), "this market has a promoter");
        assertFalse(_hasPromo(midPlain), "that market has none");
    }

    // ===== Definition side (Markets) =====

    /// The condition is `finalizedCount == usedCount`, not `== n`.
    /// Once both used options are finalized, `finalizedReady` must be true, while `finalizedCount == 2 < n == 4`.
    /// An implementation that checks `== n` fails this test, and for it the flag can never become true
    /// (`finalizeOption` on options 2 and 3 is stopped by `OptionNeverUsed`).
    function test_ready_is_usedCount_not_n() public {
        vm.warp(uint256(END) + 1);
        assertFalse(markets.marketView(midPromo).finalizedReady, "not finalized yet");

        markets.finalizeOption(midPromo, 0);
        assertFalse(markets.marketView(midPromo).finalizedReady, "one finalized is not enough");
        markets.finalizeOption(midPromo, 1);
        assertTrue(markets.marketView(midPromo).finalizedReady, "ready once both are finalized");

        assertEq(uint256(markets.marketView(midPromo).finalizedCount), 2, "only 2 finalized");
        assertEq(uint256(markets.marketView(midPromo).n), 4, "while n is 4: a `== n` check fails here");

        // And an option nobody bought into cannot be finalized, so a `== n` check can never be met
        vm.expectRevert(abi.encodeWithSignature("OptionNeverUsed(uint256,uint8)", midPromo, uint8(2)));
        markets.finalizeOption(midPromo, 2);
    }

    /// `finalizeOption` gates one by one; a rejected call has no side effects at all
    function test_finalizeOption_gates_have_no_side_effects() public {
        uint8 cnt0 = markets.marketView(midPromo).finalizedCount;

        // not expired yet
        vm.expectRevert(abi.encodeWithSignature("MarketNotEnded(uint256)", midPromo));
        markets.finalizeOption(midPromo, 0);

        vm.warp(uint256(END) + 1);

        // market does not exist
        vm.expectRevert(abi.encodeWithSignature("MarketNotFound(uint256)", uint256(999)));
        markets.finalizeOption(999, 0);
        // option out of range
        vm.expectRevert(abi.encodeWithSignature("InvalidOption()"));
        markets.finalizeOption(midPromo, 4);
        // never used
        vm.expectRevert(abi.encodeWithSignature("OptionNeverUsed(uint256,uint8)", midPromo, uint8(3)));
        markets.finalizeOption(midPromo, 3);
        assertEq(uint256(markets.marketView(midPromo).finalizedCount), uint256(cnt0), "not counted even once");
        assertFalse(markets.optionView(midPromo, 0).finalized, "not marked finalized");

        // finalizing once succeeds; a second time is rejected
        markets.finalizeOption(midPromo, 0);
        assertTrue(markets.optionView(midPromo, 0).finalized, "this time it is finalized");
        vm.expectRevert(abi.encodeWithSignature("AlreadyFinalized(uint256,uint8)", midPromo, uint8(0)));
        markets.finalizeOption(midPromo, 0);
        assertEq(uint256(markets.marketView(midPromo).finalizedCount), uint256(cnt0) + 1, "counted only once");
    }

    /// Settlement does not stand in for finalization: after `applySettlement` runs, the options are still not
    /// finalized and the count is unchanged. An implementation that moves `finalizedCount += 1` into
    /// `applySettlement` fails this test.
    function test_settlement_does_not_finalize() public {
        _resolveTo(midPlain, 0);
        uint8 cnt0 = markets.marketView(midPlain).finalizedCount;
        assertEq(uint256(cnt0), 0, "precondition: none finalized");

        // With no promoter the creator can claim right away (the test below covers exactly this);
        // this claim triggers lazy settlement
        _claimCreatorFee(midPlain);
        assertTrue(markets.marketView(midPlain).applied, "settlement really ran");

        assertEq(uint256(markets.marketView(midPlain).finalizedCount), 0, "settlement did not finalize anything");
        assertFalse(markets.optionView(midPlain, 0).finalized, "winning option not marked either");
        assertFalse(markets.marketView(midPlain).finalizedReady, "so still not ready");
    }

    /// Finalization does not change anyone's position or the winner weights: identical to the wei before and after.
    /// (Finalization only advances T to `endTime` and adds the weights into the market-level denominators; it
    /// should leave positions untouched.)
    function test_finalize_does_not_change_positions_or_weights() public {
        vm.warp(uint256(END) + 1);
        uint256 wBefore = markets.settleInputs(midPromo, 0).wWeight;
        uint256 pBefore = markets.settleInputs(midPromo, 0).wPrincipal;

        markets.finalizeOption(midPromo, 0);
        markets.finalizeOption(midPromo, 1);

        assertEq(markets.settleInputs(midPromo, 0).wWeight, wBefore, "winner weight identical to the wei");
        assertEq(markets.settleInputs(midPromo, 0).wPrincipal, pBefore, "winner principal identical to the wei");
    }

    /// Settle then finalize vs finalize then settle: `promoDen / promoNum / Gw` identical to the wei (order does not
    /// matter)
    function test_finalize_and_settle_order_does_not_matter() public {
        uint256 snap = vm.snapshotState();

        // Route A: finalize first, then settle
        _resolveTo(midPromo, 0);
        markets.finalizeOption(midPromo, 0);
        markets.finalizeOption(midPromo, 1);
        _claimCreatorFee(midPromo);
        uint256 denA = markets.marketView(midPromo).promoDen;
        uint256 numA = markets.marketView(midPromo).promoNum;
        uint256 gwA = markets.settleInputs(midPromo, 0).wWeight;

        vm.revertToState(snap);

        // Route B: settle first, then finalize
        _resolveTo(midPromo, 0);
        _claimPosition(midPromo, BOB, 0, 1); // any claim, to trigger lazy settlement
        markets.finalizeOption(midPromo, 0);
        markets.finalizeOption(midPromo, 1);
        assertEq(markets.marketView(midPromo).promoDen, denA, "promoDen does not depend on order");
        assertEq(markets.marketView(midPromo).promoNum, numA, "promoNum does not depend on order");
        assertEq(markets.settleInputs(midPromo, 0).wWeight, gwA, "Gw does not depend on order");
        assertTrue(denA > 0 && numA > 0, "both values non-zero, so this test is not 0 == 0");
    }

    // ===== Consumer side (Settlement) =====

    /// With a promoter and not yet finalized, the creator fee cannot be claimed: the error is
    /// `ItemNotClaimable(i, mid, kind)`. Once finalized it can be claimed. This is the only thing `finalizedReady`
    /// blocks.
    function test_creator_fee_blocked_until_finalized_when_has_promoter() public {
        _resolveTo(midPromo, 0);
        assertFalse(markets.marketView(midPromo).finalizedReady, "precondition: not finalized yet");

        vm.expectRevert(
            abi.encodeWithSignature(
                "ItemNotClaimable(uint256,uint256,uint8)", uint256(0), midPromo, uint8(ItemKind.CREATOR_FEE)
            )
        );
        _claimCreatorFee(midPromo);

        vm.warp(block.timestamp + 1);
        markets.finalizeOption(midPromo, 0);
        markets.finalizeOption(midPromo, 1);
        assertTrue(markets.marketView(midPromo).finalizedReady, "finalized");

        uint256 b0 = stable.balanceOf(CREATOR);
        _claimCreatorFee(midPromo);
        assertTrue(stable.balanceOf(CREATOR) > b0, "now claimable");
    }

    /// No promoter: the order of the two checks. The `hasPromo` branch comes first, so the full amount is paid
    /// without waiting for finalization. An implementation that moves the `hasPromo` check after `finalizedReady`
    /// fails this test.
    function test_creator_fee_paid_immediately_when_no_promoter() public {
        _resolveTo(midPlain, 0);
        assertFalse(markets.marketView(midPlain).finalizedReady, "precondition: likewise not finalized");
        assertFalse(_hasPromo(midPlain), "precondition: no promoter");

        uint256 b0 = stable.balanceOf(CREATOR);
        _claimCreatorFee(midPlain);
        assertTrue(stable.balanceOf(CREATOR) > b0, "paid without waiting for finalization");
    }

    /// The promoter's own payout is held by the same gate
    function test_referral_blocked_until_finalized() public {
        _resolveTo(midPromo, 0);
        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(uint8(ItemKind.REFERRAL), midPromo, 0, 0);

        vm.prank(PROMO);
        vm.expectRevert(
            abi.encodeWithSignature(
                "ItemNotClaimable(uint256,uint256,uint8)", uint256(0), midPromo, uint8(ItemKind.REFERRAL)
            )
        );
        settlement.claim(items, PayOut(false, false));

        vm.warp(block.timestamp + 1);
        markets.finalizeOption(midPromo, 0);
        markets.finalizeOption(midPromo, 1);

        uint256 b0 = stable.balanceOf(PROMO);
        vm.prank(PROMO);
        settlement.claim(items, PayOut(false, false));
        assertTrue(stable.balanceOf(PROMO) > b0, "promoter can claim after finalization");
    }

    /// The preview must tell the truth: "not claimable yet" is not "nothing owed".
    ///
    /// The two tests above pin that `claim` reverts. If `previewClaim` on the same item returned `NOTHING_OWED`
    /// (which means "there was never anything"), then for someone who is owed but whose turn has not come yet,
    /// a non-reverting query would give the opposite answer: the frontend would show "nothing to claim" when the
    /// right answer is "you are owed; wait for finalization". `_owed` sets `NOT_READY` in the one place shared by
    /// claim and preview, and the preview passes it through unchanged.
    ///
    /// The test pins three things together and is incomplete without any one of them: the preview status, the
    /// preview reason code, and `claim` still reverting (claiming must not be loosened along the way).
    function test_preview_says_not_ready_rather_than_nothing_owed() public {
        _resolveTo(midPromo, 0);
        assertFalse(markets.marketView(midPromo).finalizedReady, "precondition: not finalized yet");

        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(uint8(ItemKind.CREATOR_FEE), midPromo, 0, 0);

        (ItemResult[] memory res,, PreviewBlock[] memory blocks) =
            settlement.previewClaim(CREATOR, items, PayOut(false, false));

        assertEq(uint256(res[0].status), uint256(uint8(ItemStatus.NOT_READY)), "preview says 'not claimable yet'");
        assertTrue(
            uint256(res[0].status) != uint256(uint8(ItemStatus.NOTHING_OWED)),
            "pinned the other way too: never 'nothing owed'"
        );
        // Pin the reason code too, so a change to the status cannot quietly break the reason code.
        // blocks.length is not asserted: nothing is paid in this batch, so `previewClaim` also appends a
        // batch-level NOTHING_TO_CLAIM.
        assertEq(
            uint256(blocks[0].reason),
            uint256(uint8(BlockReason.ITEM_NOT_CLAIMABLE)),
            "reason code is still ITEM_NOT_CLAIMABLE"
        );
        assertEq(blocks[0].itemIndex, 0, "points to item 0");

        vm.expectRevert(
            abi.encodeWithSignature(
                "ItemNotClaimable(uint256,uint256,uint8)", uint256(0), midPromo, uint8(ItemKind.CREATOR_FEE)
            )
        );
        _claimCreatorFee(midPromo);

        // After finalization the same item turns PAID: this shows the status above is temporary.
        // Without it, an implementation that always returns `NOT_READY` would also pass everything above.
        vm.warp(block.timestamp + 1);
        markets.finalizeOption(midPromo, 0);
        markets.finalizeOption(midPromo, 1);
        (res,, blocks) = settlement.previewClaim(CREATOR, items, PayOut(false, false));
        assertEq(uint256(res[0].status), uint256(uint8(ItemStatus.PAID)), "after finalization the preview turns PAID");
        assertEq(blocks.length, 0, "no block left");
    }

    /// Trader claims are not gated by this (only the creator fee and the referral payout read `finalizedReady`)
    function test_trader_claim_is_not_gated_by_finalized() public {
        _resolveTo(midPromo, 0);
        assertFalse(markets.marketView(midPromo).finalizedReady, "precondition: not finalized");
        uint256 b0 = stable.balanceOf(BOB);
        _claimPosition(midPromo, BOB, 0, 1);
        assertTrue(stable.balanceOf(BOB) > b0, "trader claims as usual");
    }

    // ===== Display side =====

    /// All three views return the same `finalizedReady` rather than each computing its own
    function test_views_agree_on_finalizedReady() public {
        vm.warp(uint256(END) + 1);
        _assertViewsAgree(midPromo, false);
        markets.finalizeOption(midPromo, 0);
        _assertViewsAgree(midPromo, false);
        markets.finalizeOption(midPromo, 1);
        _assertViewsAgree(midPromo, true);
    }

    function _assertViewsAgree(uint256 mid, bool want) internal view {
        assertTrue(markets.marketView(mid).finalizedReady == want, "marketView");
        assertTrue(markets.weightView(mid).finalizedReady == want, "weightView");
        assertTrue(markets.settleInputs(mid, 0).finalizedReady == want, "settleInputs");
    }

    /// `hasPromo` is not in `marketView`; read it from `claimInputs` with `InputKind.CREATOR`
    function _hasPromo(uint256 mid) internal view returns (bool) {
        return markets.claimInputs(mid, CREATOR, uint8(InputKind.CREATOR), 0, 0).hasPromo;
    }

    // ----- Fixture helpers -----

    /// Drives the market to LOCKED: expiry → the creator reports locally within the 12-hour exclusive period →
    /// no challenge, and the verification window passes
    function _resolveTo(uint256 mid, uint8 option) internal {
        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        outcome.report(mid, option, PayIn.STABLE);
        vm.warp(uint256(END) + 1 hours + 12 hours + 1);
        (uint8 st, uint8 res,,) = outcome.resolution(mid);
        assertEq(uint256(st), uint256(uint8(Status.LOCKED)), "precondition: market locked");
        assertEq(uint256(res), uint256(option), "precondition: the reported option is the one locked");
    }

    function _claimCreatorFee(uint256 mid) internal {
        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(uint8(ItemKind.CREATOR_FEE), mid, 0, 0);
        vm.prank(CREATOR);
        settlement.claim(items, PayOut(false, false));
    }

    function _claimPosition(uint256 mid, address who, uint8 option, uint32 pid) internal {
        option;
        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(uint8(ItemKind.POSITION), mid, 0, pid);
        vm.prank(who);
        settlement.claim(items, PayOut(false, false));
    }
}
