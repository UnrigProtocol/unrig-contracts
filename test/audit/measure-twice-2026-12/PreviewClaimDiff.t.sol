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

/// Preview vs actual claim: `previewClaim` and `claim` match field by field; `earlyIn`, kept in a packed slot of Mkt,
/// is not corrupted by later writes to the same slot.
///
/// Differential scenario: CREATOR holds several roles at once: creator of market A (and holder of its creator bond),
/// winner on option 0 in both A and B, and promoter in market B (CAROL's buy in B names him; B is created by DAVE).
/// CAROL's buy in A also names him; a creator may promote their own market, so that is recorded as usual.
/// Claim items: A's POSITION, CREATOR_FEE, CREATOR_BOND; B's POSITION, REFERRAL (option 1).
/// A random subset in random order, with A / B each settled beforehand or not at random; then preview and claim
/// are compared.
contract PreviewClaimDiffTest is AuditBase {
    uint256 midA;
    uint256 midB;

    function setUp() public {
        _boot();
        vm.prank(CREATOR);
        admin.registerPromoter();
        midA = createMarket(CREATOR, 0, START, END, 3);
        midB = createMarket(DAVE, 0, START, END, 3); // B is created by DAVE; CREATOR promotes in B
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

    function _pool(bool withBond) internal view returns (ClaimItem[] memory p) {
        p = new ClaimItem[](withBond ? 5 : 4);
        p[0] = _item(ItemKind.POSITION, midA, 0, 0);
        p[1] = _item(ItemKind.CREATOR_FEE, midA, 0, 0);
        p[2] = _item(ItemKind.POSITION, midB, 0, 0);
        p[3] = _item(ItemKind.REFERRAL, midB, 1, 0);
        if (withBond) {
            p[4] = _item(ItemKind.CREATOR_BOND, midA, 0, 0); // CREATOR is the creator of A only
        }
    }

    /// Picks a non-empty, shuffled subset of the pool from the seed (duplicates allowed: a repeated item must be
    /// ALREADY_CLAIMED in both preview and claim)
    function _pick(ClaimItem[] memory p, uint256 seed) internal pure returns (ClaimItem[] memory items) {
        uint256 n = 1 + (seed % p.length);
        items = new ClaimItem[](n);
        for (uint256 i = 0; i < n; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            items[i] = p[seed % p.length];
        }
    }

    function _compare(ClaimItem[] memory items, bool expectEarlyEqual) internal {
        (ItemResult[] memory pr, Receipt memory prc,) = settlement.previewClaim(CREATOR, items, _out());
        vm.prank(CREATOR);
        (ItemResult[] memory res, Receipt memory rc) = settlement.claim(items, _out());
        assertEq(prc.stableTotal, rc.stableTotal, "stableTotal");
        assertEq(prc.usdcOut, rc.usdcOut, "usdcOut");
        assertEq(prc.stableDust, rc.stableDust, "stableDust");
        assertEq(prc.ethTotal, rc.ethTotal, "ethTotal");
        assertTrue(prc.asEth == rc.asEth, "asEth");
        assertEq(prc.unrigTotal, rc.unrigTotal, "unrigTotal");
        for (uint256 i = 0; i < items.length; ++i) {
            assertEq(uint256(pr[i].status), uint256(res[i].status), "status");
            assertEq(pr[i].stableAmt, res[i].stableAmt, "stableAmt");
            assertEq(pr[i].ethAmt, res[i].ethAmt, "ethAmt");
            assertEq(pr[i].unrigAmt, res[i].unrigAmt, "unrigAmt");
        }
        if (expectEarlyEqual) assertEq(prc.earlyTotal, rc.earlyTotal, "earlyTotal");
        else assertLe(prc.earlyTotal, rc.earlyTotal, "earlyTotal: the preview may under-report, never over-report");
    }

    /// No bond items: any subset, any order, settled or not; all seven receipt fields and the four fields of each item
    /// are equal
    function test_diff_without_bond_items_all_fields_equal(uint256 seed, bool settleA, bool settleB) public {
        if (settleA) settlement.settle(midA);
        if (settleB) settlement.settle(midB);
        _compare(_pick(_pool(false), seed), true);
    }

    /// With bond items, markets not yet settled (settled within the claim): all equal as well
    function test_diff_with_bond_items_unsettled_all_fields_equal(uint256 seed) public {
        _compare(_pick(_pool(true), seed), true);
    }

    /// With bond items, markets already settled: all seven receipt fields and the four fields of each item are equal
    /// (an implementation that takes the run's earlyIn from its first item under-reports earlyTotal here)
    function test_diff_with_bond_items_settled_all_fields_equal(uint256 seed) public {
        settlement.settle(midA);
        settlement.settle(midB);
        _compare(_pick(_pool(true), seed), true);
    }

    // ===== earlyIn is in the high 96 bits of packed slot M2; later writes to the same slot leave it alone =====

    function _m2(uint256 mid) internal view returns (uint256) {
        // mkt is at top-level slot 1: first slot of mkt[mid] = keccak256(mid . 1), M2 = first slot + 2
        return uint256(vm.load(address(markets), bytes32(uint256(keccak256(abi.encode(mid, uint256(1)))) + 2)));
    }

    function test_earlyIn_slot_position_and_survives_later_writes() public {
        uint256 mid = createMarket(CREATOR, 0, uint40(block.timestamp), uint40(block.timestamp + 1 days), 3);
        _buy(BOB, mid, 0, X, address(0));
        _buy(CAROL, mid, 1, X, address(0));
        uint256 e = block.timestamp + 1 days;
        vm.warp(e + 1 hours);
        vm.prank(CREATOR);
        outcome.report(mid, 0, PayIn.STABLE);
        vm.warp(e + 14 hours);
        uint256 before = _m2(mid);
        assertEq(before >> 160, 0, "earlyIn = 0 before settlement");
        settlement.settle(mid); // no wrap-up first: settle comes before finalizeOption
        uint256 w = _m2(mid);
        assertEq(w >> 160, 50_000e18, unicode"earlyIn in bytes 20–31 of M2 = 8000 × 6.25");
        assertEq(w & ((1 << 160) - 1), before & ((1 << 160) - 1), "writing earlyIn left the low 160 bits untouched");
        // finalizedCount (byte 19) of the same slot is written again after settlement
        markets.finalizeOption(mid, 0);
        markets.finalizeOption(mid, 1);
        uint256 w2 = _m2(mid);
        assertEq(w2 >> 160, 50_000e18, "finalizeOption writing finalizedCount leaves earlyIn unchanged");
        assertEq((w2 >> 152) & 0xff, 2, "finalizedCount = 2");
        assertEq((w2 >> 144) & 0xff, 2, "usedCount = 2");
        assertEq((w2 >> 80) & 0xffffffffffffffff, 1, "bondEntries = 1");
        // claims then work as usual
        Receipt memory rb = _claimChecked(BOB, _one(ItemKind.POSITION, mid, 0, 0));
        assertEq(rb.earlyTotal, 43_750e18, "BOB early");
        Receipt memory rc = _claimChecked(CREATOR, _one(ItemKind.CREATOR_FEE, mid, 0, 0));
        assertEq(rc.earlyTotal, 6_250e18, "creator early");
    }
}
