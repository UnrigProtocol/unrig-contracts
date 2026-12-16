// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakeLedger} from "../../src/split/StakeLedger.sol";
import {StakeFund} from "../../src/split/StakeFund.sol";
import {StakeVote} from "../../src/split/StakeVote.sol";

/// Split layout: a vote cannot be changed once the reveal phase opens.
///
/// The guard `nowTs + H24 < R` is in `StakeVote.setVoteEscrow`, on both the decrease/withdraw branch and the
/// increase branch. `R` is the reveal deadline `E + 168h`, so the guard is equivalent to `nowTs < E + 144h`,
/// i.e. before the reveal phase opens (no change and no withdrawal during the reveal phase;
/// WP Ch.5, "Blind Voting").
///
/// ═════ Why this has to be tested from the staking side ═════
///
/// `SovereignVoting.withdrawCommit` has its own check `Windows.commitOpen(nowTs, c.E)`, whose upper bound is
/// `nowTs < E + 144h`: exactly the same bound as this staking-side guard. With an honest SovereignVoting the
/// staking-side guard never fires; delete `+ H24` and no test on the normal path fails.
/// It is a second line of defense against a dishonest SovereignVoting.
///
/// Without it, a compromised SovereignVoting could let a voter watch other people's votes during the reveal
/// phase and then withdraw their own. That breaks blind voting: each vote can be revealed only by its owner and
/// cannot be copied, and voting for the answer you truly believe is correct is the only positive-expected-value
/// strategy. The "see the distribution → follow the crowd" behavior that blind voting is meant to prevent would
/// come straight back (WP Ch.5, "Blind Voting").
///
/// ═════ Division of work with `TrustBoundary.t.sol` ═════
///
/// That file's split layout is not wired for real staking (the `staking` field of `ledger` is a dummy address),
/// so it can only exercise the caller checks and cannot reach `state == 1`. This file rebuilds the
/// three-contract wiring of `StakingLayoutEquivalence.t.sol::_deployThree`, but without a real SovereignVoting:
/// VOTING is a minimal stub that the test pranks as, which is the cleanest form of a dishonest SovereignVoting.
/// The stub exists only so that `_stepStart` can read `periodAgg`.
/// Boundary processing (`StakingGlobal._step` → `StakingGlobal._stepStart`) is the only place in the system that
/// uses a reading from an external contract directly as accounting input; with VOTING set to an EOA, that call
/// goes to an address with no code and the whole `advance` reverts. Returning (0, 0) means "nobody voted
/// correctly or incorrectly in this period": no boost, and `cut.D` is not disturbed. This file measures step
/// counts, not accounting.
contract MinVoting {
    function periodAgg(uint32) external pure returns (uint96, uint96) {
        return (0, 0);
    }
}

/// ═════ Also in this file: the `advance` step limit ═════
///
/// This is deliberate: this is the only fixture in the test tree that sets boundary flags in the split layout.
/// Period boundaries are flagged only by votes (`_setFlag` in `_escrowG`); `inject` flags none. Without a
/// successful escrow there is no flag, the `while (n < maxSteps)` loop in `_advance` never runs, and a step-limit
/// test would test nothing. Every test in this file makes a successful escrow.
contract EscrowClosedSplitTest is TestBase {
    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;

    AdminStub admin;
    Token tok;
    ERC20Mock a0;
    ERC20Mock a1;
    StakeLedger ledger;
    StakeFund fund;
    StakeVote vote;

    address VOTING; // minimal SovereignVoting stub; pranking as it plays a dishonest SovereignVoting
    address constant V = address(0xB0B);
    uint96 constant AMT = 1_000e18;

    bytes4 constant ESCROW_CLOSED = bytes4(keccak256("EscrowClosed()"));

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        tok = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0 = new ERC20Mock("DAI", "DAI", 18);
        a1 = new ERC20Mock("WETH", "WETH", 18);
        VOTING = address(new MinVoting()); // deploy before predicting addresses, or the nonces will not match

        uint64 n = vm.getNonce(address(this));
        address pFund = _addr(address(this), n + 1);
        address pVote = _addr(address(this), n + 2);

        ledger = new StakeLedger(_cfg(address(0), pFund));
        fund = new StakeFund(_cfg(address(ledger), pFund), pVote);
        assertEq(address(fund), pFund, "fund addr");
        vote = new StakeVote(VOTING, address(fund), address(tok), U0, 0);
        assertEq(address(vote), pVote, "vote addr");

        // Stake 20 × AMT: the allowance is 10% of the stake, which leaves ample room
        tok.transfer(V, uint256(AMT) * 20);
        vm.startPrank(V);
        tok.approve(address(fund), type(uint256).max);
        fund.stake(uint96(uint256(AMT) * 20), 0);
        vm.stopPrank();
        // The allowance uses the balance 3 days before the commit, so it is 0 right after staking
        // (WP Ch.5, "Voting Eligibility and Allowance")
        vm.warp(block.timestamp + 80 hours);
    }

    function _cfg(address ledger_, address staking_) internal view returns (StakingCfg memory) {
        return StakingCfg({
            voting: VOTING,
            token: address(tok),
            asset0: address(a0),
            asset1: address(a1),
            converter: address(0xC0f7),
            ledger: ledger_,
            staking: staking_,
            u0: U0,
            minterIndex: 0
        });
    }

    function _addr(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    /// Calls `setVoteEscrow` as SovereignVoting; returns the revert selector (0 on success)
    function _escrow(uint256 mid, uint96 amount, uint40 R) internal returns (bytes4) {
        vm.prank(VOTING);
        (bool ok, bytes memory ret) = address(vote)
            .call(
                abi.encodeWithSignature(
                    "setVoteEscrow(address,uint256,uint96,uint40,uint40,uint32)",
                    V,
                    mid,
                    amount,
                    R,
                    uint40(0),
                    uint32(0)
                )
            );
        if (ok) return bytes4(0);
        return ret.length >= 4 ? bytes4(ret) : bytes4(0xffffffff);
    }

    // ══════════════════════════════════════════════════════════════

    /// Pinning test. Withdrawal is allowed only before the reveal phase opens (WP Ch.5, "Blind Voting").
    ///
    /// Two cases with the same `R`; the inside and outside points are one second apart:
    /// `nowTs + 24h == R − 1` is allowed, `nowTs + 24h == R` is blocked.
    /// Only a one-second gap tells them apart: with a wider gap, a mutation such as `<` → `<=` would pass either
    /// way.
    function test_split_withdraw_is_closed_once_the_reveal_window_opens() public {
        uint40 R = uint40(block.timestamp + 36 hours);
        assertEq(bytes32(_escrow(1, AMT, R)), bytes32(0), "precondition: first commit on case 1 succeeds");
        assertEq(bytes32(_escrow(2, AMT, R)), bytes32(0), "precondition: case 2 succeeds too, with the same R");

        vm.warp(uint256(R) - 24 hours - 1);
        assertTrue(uint256(block.timestamp) + 24 hours < R, "precondition: nowTs + 24h is strictly less than R");
        assertEq(bytes32(_escrow(1, 0, R)), bytes32(0), "positive control: withdrawal allowed before reveal opens");

        vm.warp(uint256(R) - 24 hours);
        assertEq(uint256(block.timestamp) + 24 hours, uint256(R), "precondition: nowTs + 24h equals R exactly");
        assertEq(
            bytes32(_escrow(2, 0, R)),
            bytes32(ESCROW_CLOSED),
            "pinned: once the reveal phase opens, withdrawal is blocked with EscrowClosed"
        );
    }

    /// Pinning test. A decrease takes the same branch and must be blocked too.
    function test_split_decrease_is_closed_too() public {
        uint40 R = uint40(block.timestamp + 36 hours);
        assertEq(bytes32(_escrow(3, AMT, R)), bytes32(0), "precondition: first commit succeeds");

        vm.warp(uint256(R) - 24 hours);
        assertEq(
            bytes32(_escrow(3, AMT / 2, R)),
            bytes32(ESCROW_CLOSED),
            "pinned: a decrease shares the withdrawal branch and is blocked once the reveal phase opens"
        );
    }

    /// Pinning test. `advance(maxSteps)` must respect the step limit the caller passes.
    ///
    /// The mutation to catch: `_advance(nowTs, maxSteps, false)` changed to
    /// `_advance(nowTs, type(uint32).max, false)`. Impact: with a large backlog of boundaries, processing them all
    /// in one call must exceed the block gas limit and revert. The backlog can then never be cleared, batching no
    /// longer works, and boundary processing locks itself up.
    ///
    /// ═════ Why no other test catches it ═════
    ///
    /// Nearly every other `advance` call in the tests passes `type(uint32).max`, where the mutation changes nothing.
    /// The only other `advance(1)` is in
    /// `GlobalInvariants.t.sol::test_positive_control_pendingBoundaries_can_be_nonzero`, and its assertion is
    /// `assertTrue(pDone < pNow || pendingBoundaries() == 0, ...)`, which has an escape hatch: a full advance
    /// satisfies the second disjunct. Worse, that fixture only calls `_inject` and never votes, so there are no
    /// flags, `pendingBoundaries()` is always 0 and the assertion always holds (although the test is named as a
    /// positive control showing that pendingBoundaries can be nonzero).
    ///
    /// This test does the opposite: it first sets real flags, then asserts that each call takes exactly one step.
    function test_advance_must_respect_the_caller_step_limit() public {
        uint40 R = uint40(block.timestamp + 36 hours);
        assertEq(
            bytes32(_escrow(7, AMT, R)),
            bytes32(0),
            "precondition: commit succeeds; this is what sets the boundary flags"
        );

        // `_escrowG` sets two flags: `g + 1` (window start) and `g + 1 + M` (window end)
        uint256 g = (uint256(R) - U0) / DELTA;
        vm.warp(U0 + (g + 1 + M) * DELTA + 1); // move past both flags

        assertEq(ledger.pendingBoundaries(), 2, "precondition: exactly two boundaries pending (not 0, not 1)");

        uint32 rem1 = ledger.advance(1);
        assertEq(uint256(rem1), 1, "pinned: allowed one step, it takes exactly one and leaves one");
        assertEq(ledger.pendingBoundaries(), 1, "pinned: exactly one fewer pending boundary");

        uint32 rem2 = ledger.advance(1);
        assertEq(uint256(rem2), 0, "one more step clears the backlog");
        assertEq(ledger.pendingBoundaries(), 0, "no pending boundaries left");
    }

    /// Pinning test. The increase branch checks against the `R` recorded at the first escrow;
    /// passing an arbitrarily late `revealEndAt` does not get around it.
    function test_split_increase_is_closed_once_the_reveal_window_opens() public {
        uint40 R = uint40(block.timestamp + 36 hours);
        assertEq(bytes32(_escrow(5, AMT, R)), bytes32(0), "precondition: first commit succeeds");

        vm.warp(uint256(R) - 24 hours - 1);
        assertEq(bytes32(_escrow(5, AMT + 1, R)), bytes32(0), "positive control: increase allowed before reveal opens");

        vm.warp(uint256(R) - 24 hours);
        assertEq(
            bytes32(_escrow(5, AMT + 2, uint40(uint256(R) + 1000 hours))),
            bytes32(ESCROW_CLOSED),
            "pinned: increase checked against the first recorded R; a late revealEndAt does not get around it"
        );
    }
}
