// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {
    PayIn,
    PayOut,
    ClaimItem,
    ItemResult,
    Receipt,
    PreviewBlock,
    ItemKind,
    Status
} from "../../src/interfaces/UnrigTypes.sol";

/// Early Rewards on the real path (all 13 contracts real).
///
/// Markets A and B are identical: BOB buys X on option 0, CAROL buys X on option 1, no promoter, no exits,
/// option 0 reported locally and locked.
/// Worked by hand (WP Ch.2; WP Ch.6): profit pool = X = 1000; minted = 10 × 1000 = 10000:
/// traders 70% = 7000 (all to BOB), creator 10% = 1000, Protocol Treasury 15% = 1500, Founding Team 5% = 500;
/// the participants' share = 8000.
///
/// Cumulative market minting is preset to 1B − 15000 (vm.store into Token's tally.minted, only so the test does
/// not have to run 100,000 real markets):
///   A settles first: all 10000 below the line ⟹ A's Early Rewards = 8000 × 6.25 = 50000;
///   B settles next: 1B − 5000 before it, only 5000 left below the line = half ⟹ B's Early Rewards
///   = 8000 × 6.25 × 1/2 = 25000, and B's settlement ends the stage.
/// BOB claims A and B in one batch (both markets settle inline during that claim):
///   Early Rewards = 7000 × 50000/8000 + 7000 × 25000/8000 = 43750 + 21875 = 65625.
/// The creator then claims the creator items of both markets: 1000 × 6.25 + 1000 × 6.25 / 2 = 6250 + 3125 = 9375.
/// Together 75000 = the sum of the two markets' Early Rewards.
contract EarlyRewardsLiveTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant X = 1_000e18;
    uint256 constant ONE_B = 1_000_000_000e18;
    uint256 constant MONTH = 30 days;

    uint40 START;
    uint40 END;
    uint256 midA;
    uint256 midB;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        fund(BOB);
        fund(CAROL);
        START = uint40(T0);
        END = uint40(T0 + 30 days);
        midA = createMarket(CREATOR, 0, START, END, 3);
        midB = createMarket(CREATOR, 0, START, END, 3);
        vm.warp(T0 + 1 hours);
        vm.startPrank(BOB);
        markets.buyIn(midA, 0, X, address(0), PayIn.STABLE);
        markets.buyIn(midB, 0, X, address(0), PayIn.STABLE);
        vm.stopPrank();
        vm.startPrank(CAROL);
        markets.buyIn(midA, 1, X, address(0), PayIn.STABLE);
        markets.buyIn(midB, 1, X, address(0), PayIn.STABLE);
        vm.stopPrank();
        // Option 0 reported locally, no challenge within 12 hours ⟹ locked; finalize the two used options
        vm.warp(uint256(END) + 1 hours);
        vm.startPrank(CREATOR);
        outcome.report(midA, 0, PayIn.STABLE);
        outcome.report(midB, 0, PayIn.STABLE);
        vm.stopPrank();
        vm.warp(uint256(END) + 14 hours);
        (uint8 st,,,) = outcome.resolution(midA);
        assertEq(uint256(st), uint256(uint8(Status.LOCKED)), "precondition: A locked");
        markets.finalizeOption(midA, 0);
        markets.finalizeOption(midA, 1);
        markets.finalizeOption(midB, 0);
        markets.finalizeOption(midB, 1);
    }

    /// Sets Token's tally.minted (low 128 bits of slot 3) to v, leaving totalHeld (high 128 bits) untouched
    function _setMinted(uint256 v) internal {
        uint256 raw = uint256(vm.load(address(unrig), bytes32(uint256(3))));
        uint256 held = raw >> 128;
        vm.store(address(unrig), bytes32(uint256(3)), bytes32((held << 128) | v));
        assertEq(unrig.minted(), v, "precondition: minted written to the right slot");
        assertEq(unrig.totalHeld(), held, "precondition: totalHeld untouched");
    }

    function _bobItems() internal view returns (ClaimItem[] memory items) {
        items = new ClaimItem[](2);
        items[0] = ClaimItem(uint8(ItemKind.POSITION), midA, 0, 0);
        items[1] = ClaimItem(uint8(ItemKind.POSITION), midB, 0, 0);
    }

    function _creatorItems() internal view returns (ClaimItem[] memory items) {
        items = new ClaimItem[](2);
        items[0] = ClaimItem(uint8(ItemKind.CREATOR_FEE), midA, 0, 0);
        items[1] = ClaimItem(uint8(ItemKind.CREATOR_FEE), midB, 0, 0);
    }

    /// Preview and actual claim are equal field for field: two markets in one batch both settle inline, and the
    /// second one crosses the 1B line
    function test_preview_equals_claim_with_two_inline_markets_crossing_the_line() public {
        _setMinted(ONE_B - 15_000e18);
        (, uint256 settledA,) = _recordSettled(midA);
        assertEq(settledA, 0, "precondition: A not settled yet (settles inline)");
        PayOut memory out = PayOut(false, false);

        (ItemResult[] memory pr, Receipt memory prc,) = settlement.previewClaim(BOB, _bobItems(), out);
        vm.prank(BOB);
        (ItemResult[] memory res, Receipt memory rc) = settlement.claim(_bobItems(), out);

        // Literals (worked by hand in the file header)
        assertEq(prc.earlyTotal, 65_625e18, "preview: 43750 + 21875");
        assertEq(rc.earlyTotal, 65_625e18, "actual: 43750 + 21875");
        assertEq(rc.unrigTotal, 14_000e18, "7000 $UNRIG from each market");
        assertEq(rc.stableTotal, 2 * 1_850e18, "per market: principal 1000 + distributable 850 (15% protocol fee)");
        // Field by field
        assertEq(prc.stableTotal, rc.stableTotal, "stableTotal");
        assertEq(prc.usdcOut, rc.usdcOut, "usdcOut");
        assertEq(prc.stableDust, rc.stableDust, "stableDust");
        assertEq(prc.ethTotal, rc.ethTotal, "ethTotal");
        assertTrue(prc.asEth == rc.asEth, "asEth");
        assertEq(prc.unrigTotal, rc.unrigTotal, "unrigTotal");
        for (uint256 i = 0; i < 2; ++i) {
            assertEq(uint256(pr[i].status), uint256(res[i].status), "status");
            assertEq(pr[i].stableAmt, res[i].stableAmt, "stableAmt");
            assertEq(pr[i].ethAmt, res[i].ethAmt, "ethAmt");
            assertEq(pr[i].unrigAmt, res[i].unrigAmt, "unrigAmt");
        }
        // Each market's Early Rewards are booked separately; the stage ends at B
        assertEq(earlyR.allocated(), 75_000e18, "A 50000 + B 25000");
        assertEq(uint256(earlyR.stageEndAt()), block.timestamp, "B crosses the line and the stage ends");
        assertEq(unrig.minted(), ONE_B + 5_000e18, "cumulative minting is 5000 past 1B");
        (uint256 cr,,,) = earlyR.accountOf(BOB);
        assertEq(cr, 65_625e18, "credited to BOB");
    }

    /// One user with both a below-the-line market and a line-crossing market: the total matches the hand
    /// calculation. The creator then claims too, and the two together = the sum of both markets' Early Rewards
    /// (the credits of one market total ≤ earlyIn; here exactly equal, zero dust)
    function test_below_line_plus_crossing_market_sum_and_per_market_bound() public {
        _setMinted(ONE_B - 15_000e18);
        vm.prank(BOB);
        settlement.claim(_bobItems(), PayOut(false, false));
        vm.prank(CREATOR);
        (, Receipt memory rcC) = settlement.claim(_creatorItems(), PayOut(false, false));
        assertEq(rcC.earlyTotal, 9_375e18, "creator: 6250 + 3125");
        assertEq(earlyR.credited(), 75_000e18, "both together = sum of the two markets' Early Rewards");
        assertEq(earlyR.heldOf(address(markets)), 0, "everything held for Markets credited out, nothing over-credited");
        assertEq(markets.claimInputs(midA, BOB, 0, 0, 0).earlyIn, 50_000e18, "A's earlyIn");
        assertEq(markets.claimInputs(midB, BOB, 0, 0, 0).earlyIn, 25_000e18, "B's earlyIn");
    }

    /// Claimed after the early stage has ended: once credited, the part already unlocked is claimable at once
    function test_claim_after_stage_end_unlocks_by_the_same_schedule() public {
        _setMinted(ONE_B - 15_000e18);
        vm.prank(BOB);
        settlement.claim(_bobItems(), PayOut(false, false)); // the stage ends with this claim
        uint256 end = earlyR.stageEndAt();
        vm.warp(end + 3 * MONTH);
        vm.prank(CREATOR);
        settlement.claim(_creatorItems(), PayOut(false, false)); // claimed three months later
        (uint256 cr, uint256 unl,,) = earlyR.accountOf(CREATOR);
        assertEq(cr, 9_375e18, "credited as usual");
        assertEq(unl, 9_375e18 * 3 / 12, "3/12 claimable as soon as credited");
        assertEq(earlyR.claim(CREATOR), 2_343.75e18, unicode"9375 × 3/12 = 2343.75, minted to the creator");
        assertEq(
            unrig.balanceOf(CREATOR) - 2_000e18,
            2_343.75e18,
            "received = creator $UNRIG from both markets 2000 + Early Rewards 2343.75"
        );
    }

    /// When EarlyRewards returns 0 (stage over), USDC / $UNRIG claims work as usual with unchanged amounts
    function test_claim_works_when_early_rewards_give_nothing() public {
        _setMinted(ONE_B);
        earlyR.markStageEnd();
        assertTrue(earlyR.stageEndAt() != 0, "precondition: stage ended");
        uint256 s0 = stable.balanceOf(BOB);
        vm.prank(BOB);
        (, Receipt memory rc) = settlement.claim(_bobItems(), PayOut(false, false));
        assertEq(rc.earlyTotal, 0, "no Early Rewards");
        assertEq(rc.stableTotal, 2 * 1_850e18, "USDC side as usual: per market 1000 + 850 (15% protocol fee)");
        assertEq(stable.balanceOf(BOB) - s0, 2 * 1_850e18, "really received");
        assertEq(rc.unrigTotal, 14_000e18, "$UNRIG minted and paid as usual");
        assertEq(earlyR.allocated(), 0, "not a single token allocated");
        assertEq(markets.claimInputs(midA, BOB, 0, 0, 0).earlyIn, 0, "earlyIn 0");
    }

    function _recordSettled(uint256 mid) internal view returns (uint8, uint256, uint8) {
        (, bool settled, uint8 st) = settlement.record(mid);
        return (0, settled ? 1 : 0, st);
    }
}
