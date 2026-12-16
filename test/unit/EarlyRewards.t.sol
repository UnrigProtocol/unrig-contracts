// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Token} from "../../src/Token.sol";
import {EarlyRewards} from "../../src/EarlyRewards.sol";

/// Early Rewards (WP Ch.6, "Early Rewards"), with the real Token and the real EarlyRewards.
///
/// This test contract is the Token's genesis minter (effective from construction), so it can reserve /
/// releaseAndMint directly to produce "cumulative market minting", then call allocate / credit as the minter.
/// Expected values are worked out by hand from the whitepaper:
///   - early stage: until cumulative minting (Protocol Treasury and Founding Team shares included, Early Rewards
///     excluded) reaches 1 billion;
///   - for every 1 $UNRIG minted to a participant, another 6.25 in Early Rewards (participant share × 6.25);
///   - a market that crosses the line gets rewards only for the part below it; the 5 billion cap is only a safety net;
///   - after the stage ends, 1/12 unlocks every full 30 days, 12 tranches in all; anyone may claim on a user's
///     behalf, but tokens are minted only to the user.
contract EarlyRewardsTest is TestBase {
    Token t;
    EarlyRewards er;

    address constant FUND = address(0xEC0F);
    address constant USER = address(0xA11CE);
    address constant BOB = address(0xB0B);
    address constant STRANGER = address(0x5AAA);
    address constant SINK = address(0x5111);
    address constant M1 = address(0x1111);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant ONE_B = 1_000_000_000e18;
    uint256 constant MONTH = 30 days;

    event Allocated(address indexed minter, uint256 participantMint, uint256 totalMint, uint256 got);
    event CreditTruncated(address indexed minter, address indexed user, uint256 requested, uint256 credited);
    event StageEnded(uint40 at, uint256 mintedAtEnd);

    function setUp() public {
        vm.warp(T0);
        // EarlyRewards is deployed first (nonce n), Token at n + 1
        address predToken = _create(address(this), vm.getNonce(address(this)) + 1);
        er = new EarlyRewards(predToken);
        t = new Token(address(this), FUND, address(er), address(this));
        assertEq(address(t), predToken, "predicted token");
        t.reserve(42_500_000_000e18); // take the whole quota at once; later steps only mint, never reserve
    }

    function _create(address d, uint256 n) internal pure returns (address) {
        bytes memory rlp;
        if (n <= 0x7f) rlp = abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n));
        else rlp = abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(rlp))));
    }

    /// Simulates one market's settlement: releaseAndMint first (participant share to SINK, the rest to M1), then
    /// allocate, in the same order as Markets
    function _settle(uint256 participant, uint256 rest) internal returns (uint256 got) {
        t.releaseAndMint(participant + rest, [SINK, M1, M1], [participant, rest, uint256(0)]);
        got = er.allocate(participant, participant + rest);
    }

    // ===== Allocation rules =====

    /// A market below the line: participant 80, total 100 ⟹ Early Rewards 80 × 6.25 = 500
    function test_allocate_below_line_full_multiplier() public {
        uint256 got = _settle(80e18, 20e18);
        assertEq(got, 500e18, unicode"80 × 6.25 = 500");
        assertEq(er.heldOf(address(this)), 500e18, "held under the minter");
        assertEq(er.allocated(), 500e18, "allocated");
        assertEq(er.stageEndAt(), 0, "stage not ended");
        assertEq(t.earlyRewardsMinted(), 0, "recorded only, nothing minted");
    }

    /// A market crossing the line gets rewards only for its part below the line: 999M minted before, this market
    /// mints 2M in total (1.6M to participants) ⟹ 1M below the line = half ⟹ Early Rewards = 1.6M × 6.25 × 1/2 = 5M
    function test_allocate_crossing_market_only_part_below_line() public {
        _settle(0, 999_000_000e18); // cumulative minting to 999M first (Treasury leg only; participant 0 ⟹ no reward)
        assertEq(er.allocated(), 0, "precondition: participant 0 means no Early Rewards");
        uint256 got = _settle(1_600_000e18, 400_000e18);
        assertEq(got, 5_000_000e18, unicode"1.6M × 6.25 × (1M / 2M) = 5M");
        assertEq(uint256(er.stageEndAt()), T0, "this market crosses the line: stage end = its block time");
        assertEq(t.minted(), 1_001_000_000e18, "cumulative minting 1,001M");
    }

    /// Exactly at the line: this market brings cumulative minting to exactly 1B ⟹ paid in full, and the stage ends with
    /// this market
    function test_allocate_exactly_reaching_line() public {
        _settle(0, 900_000_000e18);
        uint256 got = _settle(80_000_000e18, 20_000_000e18);
        assertEq(got, 500_000_000e18, unicode"all below the line: 80M × 6.25 = 500M");
        assertEq(t.minted(), ONE_B, "exactly 1B");
        assertTrue(er.stageEndAt() != 0, "stage ends on reaching 1B");
    }

    /// The very first market crosses: total 2B, participants 1.6B ⟹ half below the line ⟹ 1.6B × 6.25 / 2 = 5B
    /// (exactly used up)
    function test_allocate_first_market_crosses() public {
        uint256 got = _settle(1_600_000_000e18, 400_000_000e18);
        assertEq(got, 5_000_000_000e18, unicode"1.6B × 6.25 × 1/2 = 5B");
        assertEq(er.allocated(), 5_000_000_000e18, "exactly 5B allocated");
    }

    /// Markets after the stage ends get nothing: returns 0 and does not revert (Early Rewards must never block a claim)
    function test_allocate_after_stage_returns_zero_no_revert() public {
        _settle(0, ONE_B);
        assertTrue(er.stageEndAt() != 0, "precondition: stage has ended");
        uint256 got = _settle(80e18, 20e18);
        assertEq(got, 0, "0 after the stage ends");
        assertEq(er.allocated(), 0, "nothing recorded");
    }

    /// Participant 0 or total 0: returns 0, no revert
    function test_allocate_zero_inputs() public {
        assertEq(er.allocate(0, 0), 0, "total 0");
        assertEq(_settle(0, 5e18), 0, "participant 0");
    }

    /// The whole early stage mints 1B, always 80% to participants: Early Rewards total exactly 5B
    /// (80% × 1B × 6.25), no more
    function test_whole_stage_allocates_exactly_cap() public {
        for (uint256 i = 0; i < 10; ++i) {
            _settle(80_000_000e18, 20_000_000e18);
        }
        assertEq(er.allocated(), 5_000_000_000e18, "exactly 5B");
        assertTrue(er.stageEndAt() != 0, "the stage and the cap run out together");
        assertEq(_settle(80e18, 20e18), 0, "nothing after that");
    }

    /// The 5B cap is only a safety net: even a minter that over-reports the participant share cannot pass 5B, and
    /// nothing reverts
    function test_cap_guards_against_misbehaving_minter() public {
        t.releaseAndMint(100e18, [SINK, M1, M1], [uint256(100e18), 0, 0]);
        // only 100 minted in total, and it reports a participant share of 1e40 against that total: the participant
        // share is capped at the total
        assertEq(er.allocate(1e40, 100e18), 625e18, unicode"participant capped at the total: 100 × 6.25");
        // a huge reported total maximizes the part below the line; the reward still stops at 5B
        t.releaseAndMint(999_999_000e18, [SINK, M1, M1], [uint256(999_999_000e18), 0, 0]);
        uint256 got = er.allocate(ONE_B * 10, ONE_B * 10);
        assertEq(er.allocated(), 5_000_000_000e18, "capped at 5B");
        assertEq(got, 5_000_000_000e18 - 625e18, "pays whatever is left under the cap");
        assertEq(er.allocate(ONE_B, ONE_B), 0, "0 once the cap is reached, no revert");
    }

    /// Only minters already effective in Token are accepted: unregistered → NotMinter, registered but not yet effective
    /// → MinterNotEffective
    function test_only_effective_minters() public {
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSignature("NotMinter()"));
        er.allocate(1, 1);
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSignature("NotMinter()"));
        er.credit(USER, 1);
        t.registerMinter(STRANGER); // effective only after 168 hours
        uint40 eff = uint40(T0 + 168 hours);
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSignature("MinterNotEffective(uint40)", eff));
        er.allocate(1, 1);
        vm.warp(eff);
        vm.prank(STRANGER);
        assertEq(
            er.allocate(0, 0),
            0,
            "callable once effective (registering a new version's minter also grants it the right to allocate)"
        );
    }

    // ===== Crediting users =====

    /// credit moves an amount from the minter's balance to the user's; beyond the minter's balance it truncates, emits
    /// CreditTruncated and does not revert
    function test_credit_moves_from_minter_and_truncates_without_revert() public {
        _settle(80e18, 20e18); // minter holds 500
        assertEq(er.credit(USER, 300e18), 300e18, "credit 300");
        vm.expectEmit(true, true, false, true, address(er));
        emit CreditTruncated(address(this), BOB, 900e18, 200e18);
        assertEq(er.credit(BOB, 900e18), 200e18, "only 200 left, truncated to 200");
        assertEq(er.heldOf(address(this)), 0, "minter's balance used up, not negative");
        assertEq(er.credited(), 500e18, "total credited to users = allocated");
        assertEq(er.credit(BOB, 1), 0, "credits 0 when the minter holds 0, no revert");
        (uint256 cu,,,) = er.accountOf(USER);
        (uint256 cb,,,) = er.accountOf(BOB);
        assertEq(cu + cb, 500e18, "the two users together hold 500");
    }

    // ===== Unlocking and claiming =====

    /// After the stage ends, 1/12 unlocks per full 30 days: 0 in month 0, k/12 in month k, everything from month 12,
    /// nothing more in month 13
    function test_unlock_schedule_each_month() public {
        _settle(96e18, 0); // 96 × 6.25 = 600, divisible by 12 (50 per tranche)
        er.credit(USER, 600e18);
        assertEq(er.claim(USER), 0, "stage not ended: 0 unlocked");
        _settle(0, ONE_B); // crosses the line, the stage ends
        uint256 end = er.stageEndAt();
        for (uint256 k = 0; k <= 13; ++k) {
            vm.warp(end + k * MONTH);
            (, uint256 unl,,) = er.accountOf(USER);
            uint256 want = k >= 12 ? 600e18 : 50e18 * k;
            assertEq(unl, want, "month k unlocks k/12");
            if (k > 0) {
                vm.warp(end + k * MONTH - 1);
                (, uint256 unlBefore,,) = er.accountOf(USER);
                assertEq(unlBefore, k - 1 >= 12 ? 600e18 : 50e18 * (k - 1), "1 s earlier: previous tranche");
            }
        }
    }

    /// Anyone can claim on a user's behalf, minting only to the user; claiming twice mints once; before unlocking the
    /// user's balance is 0 and totalSupply excludes what is not yet minted
    function test_claim_mints_to_user_once() public {
        _settle(96e18, 0);
        er.credit(USER, 600e18);
        _settle(0, ONE_B);
        uint256 supply0 = t.totalSupply();
        assertEq(t.balanceOf(USER), 0, "no tokens before unlocking (cannot transfer, stake or vote)");
        vm.warp(er.stageEndAt() + 3 * MONTH);
        vm.prank(STRANGER);
        assertEq(er.claim(USER), 150e18, unicode"3 months: 3/12 × 600 = 150");
        assertEq(t.balanceOf(USER), 150e18, "minted to the user");
        assertEq(t.balanceOf(STRANGER), 0, "the caller claiming on the user's behalf gets nothing");
        assertEq(er.claim(USER), 0, "claiming again at the same moment gives 0");
        assertEq(t.totalSupply(), supply0 + 150e18, "totalSupply grows only by what was minted");
        assertEq(t.earlyRewardsMinted(), 150e18, "Token counts it separately");
        assertEq(t.minted(), 2 * 0 + 96e18 + ONE_B, "the market minting count excludes Early Rewards");
        vm.warp(er.stageEndAt() + 12 * MONTH);
        assertEq(er.claim(USER), 450e18, "after 12 full months: claim the remaining 450");
        assertEq(er.claimedTotal(), 600e18, "claimedTotal");
    }

    /// Credited only after the stage ended (or even after the unlock period): what is already unlocked is paid out on
    /// claim
    function test_late_credit_is_unlocked_by_the_same_schedule() public {
        _settle(96e18, 0);
        _settle(0, ONE_B);
        vm.warp(er.stageEndAt() + 6 * MONTH);
        er.credit(USER, 600e18); // the user claims this market only 6 months later
        assertEq(er.claim(USER), 300e18, "6/12 claimable as soon as it is credited");
        vm.warp(er.stageEndAt() + 20 * MONTH);
        er.credit(BOB, 0); // no-op
        assertEq(er.claim(USER), 300e18, "after 12 months: all of the rest claimable");
    }

    /// Fallback: if a minter crossed the line without calling allocate, anyone can call markStageEnd to record the end
    /// time; it is recorded once only
    function test_markStageEnd_fallback() public {
        assertEq(er.markStageEnd(), 0, "line not reached: nothing recorded");
        t.releaseAndMint(ONE_B, [SINK, M1, M1], [ONE_B, 0, 0]); // allocate not called
        assertEq(er.stageEndAt(), 0, "precondition: not recorded yet");
        vm.warp(T0 + 5);
        vm.prank(STRANGER);
        assertEq(uint256(er.markStageEnd()), T0 + 5, "the fallback records the current time");
        vm.warp(T0 + 99);
        assertEq(uint256(er.markStageEnd()), T0 + 5, "recorded once only");
    }

    /// No address other than EarlyRewards can mint Early Rewards (the Token-side half of the cap)
    function test_token_mint_only_from_early_rewards() public {
        vm.expectRevert(abi.encodeWithSignature("NotEarlyRewards()"));
        t.mintEarlyRewards(USER, 1);
    }

    // ===== Invariants (fuzz) =====

    /// After any sequence of settle + credit: total credited to users ≤ allocated ≤ 5B; minter's balance =
    /// allocated − credited
    function testFuzz_invariants(uint256[6] memory p, uint256[6] memory r, uint256[6] memory c) public {
        uint256 creditedSum;
        for (uint256 i = 0; i < 6; ++i) {
            uint256 pi = bound(p[i], 0, 500_000_000e18);
            uint256 ri = bound(r[i], 0, 500_000_000e18);
            _settle(pi, ri);
            uint256 ci = bound(c[i], 0, 6_000_000_000e18);
            creditedSum += er.credit(i % 2 == 0 ? USER : BOB, ci);
            assertLe(er.credited(), er.allocated(), unicode"credited ≤ allocated");
            assertLe(er.allocated(), 5_000_000_000e18, unicode"allocated ≤ 5B");
            assertEq(er.heldOf(address(this)), er.allocated() - er.credited(), unicode"held = allocated − credited");
        }
        assertEq(creditedSum, er.credited(), "sum of credit return values = credited");
    }
}
