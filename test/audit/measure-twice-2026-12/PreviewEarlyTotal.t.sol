// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {AuditBase} from "./AuditBase.sol";
import {
    PayIn,
    PayOut,
    ClaimItem,
    ItemResult,
    Receipt,
    ItemKind,
    ItemStatus
} from "../../../src/interfaces/UnrigTypes.sol";

/// Preview vs actual earlyTotal on an already-settled market when, in one claim batch, a bond item comes before an
/// item that carries $UNRIG: previewClaim's Receipt.earlyTotal must equal the Early Rewards that claim books, and the
/// two receipts must match field by field.
///
/// What this guards against (src/Settlement.sol):
///   - `_runAdd` sets `runEarlyIn` for a run of consecutive debits on the same market;
///   - BOND / CREATOR_BOND items go through `_entitledBond`, which does not fill `Ent.earlyIn`, so their
///     `Owed.earlyIn` is always 0;
///   - on a settled market `sim == false`, so `eIn = o.earlyIn = 0` for those items (in `_previewItem`). An
///     implementation that takes `runEarlyIn` from the item holding the run's first non-zero debit gets 0 when the
///     bond item comes first; the POSITION / CREATOR_FEE / REFERRAL items later in the run do not change it, and
///     `_flushRun` skips the whole run when `runEarlyIn == 0`. The preview then reports earlyTotal = 0;
///   - the actual claim (`Markets.payClaims`) computes each debit from mkt.earlyIn, whatever the order.
/// When the market is not yet settled (settled within the claim), `eIn = simE` for every item, so nothing goes wrong;
/// that is why tests that only cover settlement within the claim cannot see this.
contract PreviewEarlyTotalTest is AuditBase {
    uint256 mid;

    function setUp() public {
        _boot();
        mid = createMarket(CREATOR, 0, START, END, 3);
        vm.warp(T0 + 1 hours);
        _buy(BOB, mid, 0, X, address(0));
        _buy(CAROL, mid, 1, X, address(0));
        _lockByCreator(mid, 0);
        markets.finalizeOption(mid, 0);
        markets.finalizeOption(mid, 1);
    }

    function _creatorItems(bool bondFirst) internal view returns (ClaimItem[] memory items) {
        items = new ClaimItem[](2);
        if (bondFirst) {
            items[0] = _item(ItemKind.CREATOR_BOND, mid, 0, 0);
            items[1] = _item(ItemKind.CREATOR_FEE, mid, 0, 0);
        } else {
            items[0] = _item(ItemKind.CREATOR_FEE, mid, 0, 0);
            items[1] = _item(ItemKind.CREATOR_BOND, mid, 0, 0);
        }
    }

    /// Settle first, then the creator previews and claims [CREATOR_BOND, CREATOR_FEE] in that order
    function test_settled_bond_item_first_preview_equals_claim() public {
        settlement.settle(mid); // anyone can settle the market first
        (, Receipt memory prc,) = settlement.previewClaim(CREATOR, _creatorItems(true), _out());
        vm.prank(CREATOR);
        (, Receipt memory rc) = settlement.claim(_creatorItems(true), _out());
        // Early Rewards pay 6.25 per $UNRIG minted to the creator: 1000 × 6.25 = 6250
        assertEq(rc.earlyTotal, 6_250e18, "claim: Early Rewards 6250");
        (uint256 credited,,,) = earlyR.accountOf(CREATOR);
        assertEq(credited, 6_250e18, "EarlyRewards did credit 6250");
        // preview and claim match field by field
        assertEq(prc.earlyTotal, 6_250e18, "preview: earlyTotal = 6250");
        _sameReceipt(prc, rc);
    }

    /// Control 1: also settled, but in the order [CREATOR_FEE, CREATOR_BOND]; the preview is correct
    function test_control_fee_item_first_is_consistent() public {
        settlement.settle(mid);
        (, Receipt memory prc,) = settlement.previewClaim(CREATOR, _creatorItems(false), _out());
        vm.prank(CREATOR);
        (, Receipt memory rc) = settlement.claim(_creatorItems(false), _out());
        assertEq(prc.earlyTotal, 6_250e18, "preview 6250");
        assertEq(rc.earlyTotal, 6_250e18, "claim 6250");
    }

    /// Control 2: the same [CREATOR_BOND, CREATOR_FEE], but the market is not yet settled (settled within the claim);
    /// the preview is correct as well
    function test_control_unsettled_market_is_consistent() public {
        (, Receipt memory prc,) = settlement.previewClaim(CREATOR, _creatorItems(true), _out());
        vm.prank(CREATOR);
        (, Receipt memory rc) = settlement.claim(_creatorItems(true), _out());
        assertEq(prc.earlyTotal, 6_250e18, "preview 6250");
        assertEq(rc.earlyTotal, 6_250e18, "claim 6250");
    }

    /// The same case for a trader: a winner who also posted a bond claims [BOND, POSITION] together
    function test_trader_with_bond_item_first() public {
        // A separate market: BOB holds a position on option 0 and also posted a bond as backup reporter
        uint256 m2 = createMarket(CREATOR, 0, uint40(block.timestamp), uint40(block.timestamp + 1 days), 3);
        _buy(BOB, m2, 0, X, address(0));
        _buy(CAROL, m2, 1, X, address(0));
        uint256 e2 = block.timestamp + 1 days;
        vm.warp(e2 + 13 hours);
        vm.prank(BOB);
        outcome.report(m2, 0, PayIn.STABLE); // the creator did not report; BOB reports as backup reporter
        vm.warp(e2 + 26 hours);
        markets.finalizeOption(m2, 0);
        markets.finalizeOption(m2, 1);
        settlement.settle(m2);
        ClaimItem[] memory items = new ClaimItem[](2);
        items[0] = _item(ItemKind.BOND, m2, 0, 0);
        items[1] = _item(ItemKind.POSITION, m2, 0, 0);
        (, Receipt memory prc,) = settlement.previewClaim(BOB, items, _out());
        vm.prank(BOB);
        (, Receipt memory rc) = settlement.claim(items, _out());
        assertEq(
            rc.stableTotal,
            200e18 + 1_850e18,
            "bond pool 200 (no creator report; shared by the winners) + principal and profit 1850 (15% protocol fee)"
        );
        assertEq(rc.earlyTotal, 43_750e18, unicode"claim: 7000 × 6.25");
        assertEq(prc.earlyTotal, 43_750e18, "preview: 43750");
        _sameReceipt(prc, rc);
    }
}
