// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {AuditBase} from "./AuditBase.sol";
import {PayIn, ClaimItem, ItemResult, Receipt, ItemKind} from "../../../src/interfaces/UnrigTypes.sol";

/// Preview vs actual claim on batches with creator-bond items at the edges of runs, settled or not: the seven receipt
/// fields and the four fields of each item must match.
///
/// Scenario as in PreviewClaimDiff: CREATOR is the creator of market A (and holder of its creator bond), a winner on
/// option 0 in A and B, and the promoter in market B (B is created by DAVE). CAROL's buy in A also names CREATOR; a
/// creator may promote their own market, so that is recorded as usual. Bond items appear only in A's runs; B's profit
/// items are POSITION and REFERRAL.
/// Instead of a random subset, the bond items are deliberately placed at the start and end of runs. A batch is made of
/// runs that alternate between A and B (the same market can have several runs); each run =
/// [optional CREATOR_BOND] + 1–3 profit items + [optional CREATOR_BOND].
/// All four settlement states are covered (A and B each settled beforehand or settled within the claim).
///
/// An implementation that takes runEarlyIn from the first item of a run under-reports earlyTotal when the market is
/// already settled and the run starts with a bond item; these tests fail on it.
contract PreviewEarlyBondRunsTest is AuditBase {
    uint256 midA;
    uint256 midB;

    function setUp() public {
        _boot();
        vm.prank(CREATOR);
        admin.registerPromoter();
        midA = createMarket(CREATOR, 0, START, END, 3);
        midB = createMarket(DAVE, 0, START, END, 3); // B is created by DAVE
        vm.warp(T0 + 1 hours);
        _buy(CREATOR, midA, 0, 700e18, address(0));
        _buy(CAROL, midA, 1, 1_300e18, CREATOR); // CREATOR is A's creator: recorded as the promoter as usual
        _buy(CREATOR, midB, 0, 333e18, address(0));
        _buy(CAROL, midB, 1, 777e18, CREATOR);
        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        outcome.report(midA, 0, PayIn.STABLE);
        vm.prank(DAVE);
        outcome.report(midB, 0, PayIn.STABLE);
        vm.warp(uint256(END) + 14 hours);
        markets.finalizeOption(midA, 0);
        markets.finalizeOption(midA, 1);
        markets.finalizeOption(midB, 0);
        markets.finalizeOption(midB, 1);
    }

    /// A: POSITION, CREATOR_FEE; B: POSITION, REFERRAL(1)
    function _profit(uint256 mid, uint256 r) internal view returns (ClaimItem memory) {
        if (r % 2 == 0) return _item(ItemKind.POSITION, mid, 0, 0);
        if (mid == midA) return _item(ItemKind.CREATOR_FEE, mid, 0, 0);
        return _item(ItemKind.REFERRAL, mid, 1, 0);
    }

    /// Batch of runs: 2–5 runs alternating between A and B; the seed picks which market starts
    function _runs(uint256 seed) internal view returns (ClaimItem[] memory items) {
        ClaimItem[] memory buf = new ClaimItem[](30);
        uint256 n;
        uint256 nr = 2 + seed % 4;
        bool onA = (seed >> 3) & 1 == 0;
        for (uint256 r = 0; r < nr; ++r) {
            seed = uint256(keccak256(abi.encode(seed, r)));
            uint256 mid = onA ? midA : midB;
            // bond at the start of the run (A only)
            if (onA && seed & 1 == 1) buf[n++] = _item(ItemKind.CREATOR_BOND, mid, 0, 0);
            uint256 np = 1 + (seed >> 1) % 3;
            for (uint256 j = 0; j < np; ++j) {
                buf[n++] = _profit(mid, seed >> (8 + 4 * j));
            }
            // bond at the end of the run (A only)
            if (onA && (seed >> 2) & 1 == 1) buf[n++] = _item(ItemKind.CREATOR_BOND, mid, 0, 0);
            onA = !onA;
        }
        items = new ClaimItem[](n);
        for (uint256 i = 0; i < n; ++i) {
            items[i] = buf[i];
        }
    }

    function _check(ClaimItem[] memory items) internal returns (Receipt memory rc) {
        Receipt memory prc;
        ItemResult[] memory pr;
        ItemResult[] memory res;
        (pr, prc,) = settlement.previewClaim(CREATOR, items, _out());
        vm.prank(CREATOR);
        (res, rc) = settlement.claim(items, _out());
        _sameReceipt(prc, rc);
        for (uint256 i = 0; i < items.length; ++i) {
            assertEq(uint256(pr[i].status), uint256(res[i].status), "status");
            assertEq(pr[i].stableAmt, res[i].stableAmt, "stableAmt");
            assertEq(pr[i].ethAmt, res[i].ethAmt, "ethAmt");
            assertEq(pr[i].unrigAmt, res[i].unrigAmt, "unrigAmt");
        }
    }

    /// Random batch of runs × the four settlement states
    function test_bond_items_at_run_edges_preview_equals_claim(uint256 seed, bool settleA, bool settleB) public {
        if (settleA) settlement.settle(midA);
        if (settleB) settlement.settle(midB);
        _check(_runs(seed));
    }

    /// Fixed case (no fuzz seed): both markets settled; an A run starting with the bond, then B (referral before
    /// position), then back to A
    function test_fixed_bond_first_runs_both_settled() public {
        settlement.settle(midA);
        settlement.settle(midB);
        ClaimItem[] memory items = new ClaimItem[](5);
        items[0] = _item(ItemKind.CREATOR_BOND, midA, 0, 0);
        items[1] = _item(ItemKind.POSITION, midA, 0, 0);
        items[2] = _item(ItemKind.REFERRAL, midB, 1, 0);
        items[3] = _item(ItemKind.POSITION, midB, 0, 0);
        items[4] = _item(ItemKind.CREATOR_FEE, midA, 0, 0);
        Receipt memory rc = _check(items);
        assertTrue(rc.earlyTotal > 0, "precondition: this batch does book Early Rewards");
        (uint256 credited,,,) = earlyR.accountOf(CREATOR);
        assertEq(credited, rc.earlyTotal, "amount credited in EarlyRewards = receipt");
    }
}
