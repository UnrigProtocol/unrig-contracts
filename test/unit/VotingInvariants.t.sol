// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, MarketsStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {Outcome} from "../../src/Outcome.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";
import {Windows} from "../../src/lib/Windows.sol";
import {RevealItem} from "../../src/interfaces/UnrigTypes.sol";

/// SovereignVoting's invariants:
/// `topVotes == max_o votes[o]`; `tie ⇔ at least two options have votes == topVotes > 0`;
/// `!tie ∧ topVotes > 0 ⇒ votes[leader] == topVotes`; `committed == Σ ballot.amount`;
/// `revealed == Σ_{revealed} ballot.amount`; `Σ_{o ≤ n} votesOf(mid, o) == revealed`
/// (`o = n` is Void; WP Ch.4, "5. Special Cases"; WP Ch.8).
///
/// All are checked after every step (commit / overwrite / withdraw / reveal / reveal on behalf).
contract VotingInvariantsTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address[6] V =
        [address(0xB001), address(0xB002), address(0xB003), address(0xB004), address(0xB005), address(0xB006)];
    uint8 constant N = 3; // options 0..2, plus Void at o = n = 3

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;
    uint256 constant MID = 1;
    uint40 END;
    bytes32 constant SALT = keccak256("cv");

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        markets = new MarketsStub();
        unrig = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0 = new ERC20Mock("DAI", "DAI", 18);
        a1 = new ERC20Mock("WETH", "WETH", 18);

        address predicted = _addrOf(address(this), vm.getNonce(address(this)) + 2);
        stk = new StakingOracleHarness(
            StakingCfg({
                voting: predicted,
                token: address(unrig),
                asset0: address(a0),
                asset1: address(a1),
                converter: address(0xC0f7),
                ledger: address(0),
                staking: address(0),
                u0: U0,
                minterIndex: 0
            })
        );
        o = new Outcome(address(markets), address(admin), predicted);
        voting = new SovereignVoting(address(stk), address(o), U0);
        assertEq(address(voting), predicted, "predicted voting");

        END = uint40(T0 + 1 days);
        markets.setBrief(MID, CREATOR, END, N, uint40(T0));

        for (uint256 i = 0; i < V.length; ++i) {
            unrig.transfer(V[i], 1_000_000e18);
            vm.startPrank(V[i]);
            unrig.approve(address(stk), type(uint256).max);
            stk.stake(500_000e18, 0);
            vm.stopPrank();
        }
    }

    function _addrOf(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _h(address v, uint8 opt) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), MID, v, opt, SALT));
    }

    /// Checks all six together
    function _checkAll() internal view {
        (uint96 top, bool tie, uint8 leader, uint96 committed, uint96 revealed) = voting.tallyOf(MID);

        // (1) committed == Σ ballot.amount
        uint256 sumAmt;
        uint256 sumRevealed;
        for (uint256 i = 0; i < V.length; ++i) {
            (uint96 amt, bool rv,) = voting.ballotOf(MID, V[i]);
            sumAmt += amt;
            if (rv) sumRevealed += amt;
        }
        assertEq(uint256(committed), sumAmt, unicode"committed == Σ ballot.amount");
        assertEq(uint256(revealed), sumRevealed, unicode"revealed == Σ_{revealed} ballot.amount");

        // (2) Σ_{o ≤ n} votesOf == revealed (o = n is Void)
        uint256 sumVotes;
        uint256 maxVotes;
        uint256 cntAtMax;
        for (uint8 opt = 0; opt <= N; ++opt) {
            uint256 v = voting.votesOf(MID, opt);
            sumVotes += v;
            if (v > maxVotes) {
                maxVotes = v;
                cntAtMax = 1;
            } else if (v == maxVotes && v > 0) {
                cntAtMax += 1;
            }
        }
        assertEq(sumVotes, uint256(revealed), unicode"Σ_{o ≤ n} votesOf == revealed (including Void)");

        // (3) topVotes == max_o votes[o]
        assertEq(uint256(top), maxVotes, "topVotes == max_o votes[o]");

        // (4) tie ⇔ at least two options have votes == topVotes > 0
        bool wantTie = maxVotes > 0 && cntAtMax >= 2;
        assertTrue(tie == wantTie, unicode"tie ⇔ at least two options tied at topVotes > 0");

        // (5) !tie ∧ topVotes > 0 ⇒ votes[leader] == topVotes
        if (!tie && top > 0) {
            assertEq(voting.votesOf(MID, leader), uint256(top), "the leader's votes must equal topVotes");
        }
    }

    // ══════════════ Cases ══════════════

    /// Commit → overwrite with another option → withdraw → reveal one by one → reveal on behalf; full check after
    /// every step
    function test_voting_invariants_across_a_sequence() public {
        vm.warp(END + Windows.B120);
        _checkAll();

        uint8[6] memory opts = [uint8(0), 1, 2, 1, 0, 3]; // the last one votes Void
        for (uint256 i = 0; i < V.length; ++i) {
            vm.prank(V[i]);
            voting.commit(MID, _h(V[i], opts[i]), uint96(1000e18 * (i + 1)), 0);
            _checkAll();
        }

        // Overwrite without raising the amount: V[3] switches to option 0
        vm.prank(V[3]);
        voting.commit(MID, _h(V[3], 0), uint96(4000e18), 0);
        opts[3] = 0;
        _checkAll();

        // Withdraw: V[4]
        vm.prank(V[4]);
        voting.withdrawCommit(MID);
        _checkAll();

        vm.warp(END + Windows.B144);
        // The first three reveal themselves
        for (uint256 i = 0; i < 3; ++i) {
            vm.prank(V[i]);
            voting.reveal(MID, opts[i], SALT);
            _checkAll();
        }
        // The rest are revealed on their behalf (V[4] withdrew, so it gets code 1 and is skipped)
        RevealItem[] memory items = new RevealItem[](3);
        items[0] = RevealItem(V[3], opts[3], SALT);
        items[1] = RevealItem(V[4], opts[4], SALT);
        items[2] = RevealItem(V[5], opts[5], SALT);
        voting.revealFor(MID, items);
        _checkAll();
    }

    /// Tie: two options get the same votes → `tie` must be true, and governance fails
    function test_voting_tie_is_detected() public {
        vm.warp(END + Windows.B120);
        vm.prank(V[0]);
        voting.commit(MID, _h(V[0], 0), 1000e18, 0);
        vm.prank(V[1]);
        voting.commit(MID, _h(V[1], 1), 1000e18, 0);
        vm.warp(END + Windows.B144);
        vm.prank(V[0]);
        voting.reveal(MID, 0, SALT);
        vm.prank(V[1]);
        voting.reveal(MID, 1, SALT);
        _checkAll();

        (, bool tie,,,) = voting.tallyOf(MID);
        assertTrue(tie, "two options tied, tie must be true");
        (bool failed,) = voting.verdictOf(MID);
        assertTrue(failed, "a tie is a governance failure (Windows.govFailed)");
    }

    /// Zero votes: nobody reveals → `topVotes == 0` → governance failure
    function test_voting_zero_reveal_is_gov_failure() public {
        vm.warp(END + Windows.B120);
        vm.prank(V[0]);
        voting.commit(MID, _h(V[0], 0), 1000e18, 0);
        vm.warp(END + Windows.B168); // the reveal phase is over and nobody revealed
        _checkAll();
        (bool failed,) = voting.verdictOf(MID);
        assertTrue(failed, "zero votes is a governance failure");
    }

    /// A Void vote (`o == n`) also counts toward `Σ votesOf == revealed` (WP Ch.5, "Blind Voting")
    function test_voting_void_option_counts() public {
        vm.warp(END + Windows.B120);
        vm.prank(V[0]);
        voting.commit(MID, _h(V[0], N), 2000e18, 0); // o = n = Void
        vm.warp(END + Windows.B144);
        vm.prank(V[0]);
        voting.reveal(MID, N, SALT);
        _checkAll();
        assertEq(voting.votesOf(MID, N), 2000e18, "Void really received votes");
        (,, uint8 leader,, uint96 revealed) = voting.tallyOf(MID);
        assertEq(uint256(leader), uint256(N), "when only Void has votes, Void is the leader");
        assertEq(uint256(revealed), 2000e18, "revealed");
    }
}
