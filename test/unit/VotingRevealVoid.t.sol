// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, MarketsStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {Outcome} from "../../src/Outcome.sol";
import {Token} from "../../src/Token.sol";
import {Staking} from "../../src/Staking.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {RevealItem} from "../../src/interfaces/UnrigTypes.sol";
import {InvalidOption} from "../../src/interfaces/UnrigErrors.sol";
import {Windows} from "../../src/lib/Windows.sol";

/// Upper bound on the revealed option (WP Ch.4, "5. Special Cases": `option` ranges over `0..n`, and
/// `n = Void` is a valid choice; `_reveal`: `option > c.n → 3 InvalidOption`).
///
/// These tests pin the rule through `revealFor`'s status codes and vote counts: `revealFor` skips bad items one
/// by one instead of reverting the whole call, so the mutation (`option > c.n` → `option >= c.n`) shows up as
/// numeric failures such as `3 != 0` and `0 != 2000…`.
///
/// Each side of the bound is pinned: `option == n` must be accepted, and `option == n + 1` must be rejected
/// (catching the opposite mutation that widens the bound by one).
/// Each precondition is a separate test marked as passing either way; one assertion per test.
contract VotingRevealVoidTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    Staking stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address constant V = address(0x901E); // votes Void
    address constant W = address(0x902E); // votes a valid plain option, as the control

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;
    uint256 constant MID = 1;
    uint40 END;
    /// Options 0..N−1 are plain options; `o = N` is Void (WP Ch.4, "5. Special Cases"; WP Ch.8)
    uint8 constant N = 3;
    bytes32 constant SALT = keccak256("rvd");

    uint96 constant AV = 2_000e18;
    uint96 constant AW = 1_000e18;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        markets = new MarketsStub();
        unrig = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0 = new ERC20Mock("DAI", "DAI", 18);
        a1 = new ERC20Mock("WETH", "WETH", 18);

        address predicted = _addrOf(address(this), vm.getNonce(address(this)) + 2);
        stk = new Staking(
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

        address[2] memory who = [V, W];
        for (uint256 i = 0; i < who.length; ++i) {
            unrig.transfer(who[i], 1_000_000e18);
            vm.prank(who[i]);
            unrig.approve(address(stk), type(uint256).max);
            vm.prank(who[i]);
            stk.stake(500_000e18, 0);
        }

        vm.warp(uint256(END) + Windows.B120); // commit phase
        vm.prank(V);
        voting.commit(MID, _h(V, N), AV, 0); // V commits to Void
        vm.prank(W);
        voting.commit(MID, _h(W, 1), AW, 0); // W commits to plain option 1
        vm.warp(uint256(END) + Windows.B144); // reveal phase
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

    function _revealFor(address v, uint8 opt) internal returns (uint8) {
        RevealItem[] memory items = new RevealItem[](1);
        items[0] = RevealItem(v, opt, SALT);
        uint8[] memory st = voting.revealFor(MID, items);
        return st[0];
    }

    // ============== Preconditions (would pass either way) ==============

    /// Precondition P1: this market's `n` is 3, the index of the Void option (WP Ch.4, "5. Special Cases").
    function test_premise_n_is_three() public view {
        (, uint8 n,,,) = voting.caseOf(MID);
        assertEq(uint256(n), uint256(N), "precondition: the case has n = 3, so Void is option 3");
    }

    /// Precondition P2: V really has a commitment waiting to be revealed.
    function test_premise_V_has_a_pending_ballot() public view {
        (uint96 a, bool revealed,) = voting.ballotOf(MID, V);
        assertEq(uint256(a), uint256(AV), "precondition: V has a 2000e18 commitment");
        revealed;
    }

    /// Precondition P3: before any reveal the Void option has 0 votes (not an idle `0 == 0`: it sets the
    /// baseline for test B).
    function test_premise_void_starts_at_zero() public view {
        assertEq(uint256(voting.votesOf(MID, N)), 0, "precondition: Void has 0 votes before any reveal");
    }

    // ============== 1. `option == n` (Void) must be accepted ==============

    /// Test A: `revealFor` returns status 0 (OK) for `option == n`.
    /// If the check becomes `option >= c.n`, this goes red as `3 != 0` (`RevealStatus.INVALID_OPTION`).
    function test_revealFor_accepts_the_void_option() public {
        assertEq(uint256(_revealFor(V, N)), 0, "WP Ch.4, \"5. Special Cases\": option == n (Void) is valid, status 0");
    }

    /// Test B: the Void option really receives the votes, not just a good status code
    /// (WP Ch.5, "Blind Voting").
    function test_the_void_option_actually_receives_the_votes() public {
        _revealFor(V, N);
        assertEq(uint256(voting.votesOf(MID, N)), uint256(AV), "Void tally = committed amount");
    }

    /// Test C: the ballot is marked revealed.
    function test_the_void_ballot_is_marked_revealed() public {
        _revealFor(V, N);
        (, bool revealed,) = voting.ballotOf(MID, V);
        assertTrue(revealed, "the ballot is marked revealed after voting Void");
    }

    /// Test D: the option recorded on the ballot is Void.
    function test_the_recorded_option_is_void() public {
        _revealFor(V, N);
        (,, uint8 opt) = voting.ballotOf(MID, V);
        assertEq(uint256(opt), uint256(N), "recorded option = Void");
    }

    /// Test E: the `revealed` total includes this vote. A vote that is revealed but left out of `revealed`
    /// would be treated as unrevealed, go into `loss`, and be penalized for nothing.
    function test_the_void_vote_counts_into_revealed() public {
        _revealFor(V, N);
        (,,,, uint96 revealed) = voting.tallyOf(MID);
        assertEq(uint256(revealed), uint256(AV), "a Void vote counts into revealed, not penalized as unrevealed");
    }

    /// Test F: when only Void has votes, Void is the leader.
    function test_void_can_lead() public {
        _revealFor(V, N);
        (,, uint8 leader,,) = voting.tallyOf(MID);
        assertEq(uint256(leader), uint256(N), "with votes only on Void, leader = Void");
    }

    /// Test G: revealing Void through `reveal` (the entry point that reverts) works too; checked by state,
    /// not by the returned bool.
    function test_the_reverting_entry_also_accepts_void() public {
        vm.prank(V);
        // solhint-disable-next-line avoid-low-level-calls
        (bool ok,) = address(voting).call(abi.encodeWithSignature("reveal(uint256,uint8,bytes32)", MID, N, SALT));
        ok; // the check is the number below, not the bool
        assertEq(uint256(voting.votesOf(MID, N)), uint256(AV), "the reveal entry point also counts a Void vote");
    }

    // ============== 2. `option == n + 1` must be rejected (the other side of the bound) ==============

    /// Test H: `revealFor` returns status 3 (INVALID_OPTION) for `option == n + 1`.
    /// Widening the bound by one more (`option > c.n + 1`) turns this red as `0 != 3`.
    function test_revealFor_rejects_one_past_void() public {
        assertEq(uint256(_revealFor(V, N + 1)), 3, "reveal rule: option > n -> status 3 InvalidOption");
    }

    /// Test I: after rejection the vote does not land in option `n + 1`.
    function test_a_rejected_option_records_no_votes() public {
        _revealFor(V, N + 1);
        assertEq(uint256(voting.votesOf(MID, N + 1)), 0, "an out-of-range option records no votes");
    }

    /// Test J: after rejection the ballot is still unrevealed (it can still be revealed with a valid option).
    function test_a_rejected_option_leaves_the_ballot_unrevealed() public {
        _revealFor(V, N + 1);
        (, bool revealed,) = voting.ballotOf(MID, V);
        assertFalse(revealed, "an out-of-range option is skipped; the ballot stays unrevealed");
    }

    /// Test K: `reveal` (the entry point that reverts) reverts with `InvalidOption()` for an out-of-range option.
    function test_the_reverting_entry_reverts_InvalidOption_past_void() public {
        vm.prank(V);
        vm.expectRevert(InvalidOption.selector);
        voting.reveal(MID, N + 1, SALT);
    }

    /// Test L (positive control): a plain option goes through as usual, showing that the tests above go red
    /// because of the bound check, not because of the fixture, the window or the hash.
    function test_positive_control_a_plain_option_still_works() public {
        _revealFor(W, 1);
        assertEq(uint256(voting.votesOf(MID, 1)), uint256(AW), "positive control: a plain option is counted");
    }
}
