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
import {KeyRaw, PersonalRaw, BallotRaw} from "../../src/interfaces/UnrigTypes.sol";
import {Windows} from "../../src/lib/Windows.sol";

/// A revote does not register again.
///
/// `setVoteEscrow` registers only on the first commit:
///
/// ```
///   first = (b.state == NONE)
///   if first: b.R = revealEndAt;  g = per(revealEndAt)
///             if uk1[voter][g].nBallots == 0: keyList[voter][keyTail++] = g
///             bucket[voter][g][nBallots_g++] = mid
///   g = per(b.R);  uk1[voter][g].c += amount − prev
/// ```
///
/// A voter changing their vote in the same market (`commit` twice) takes the overwrite path of
/// `SovereignVoting._commitOne`: `c.committed = c.committed − prev + amount`; on the Staking side only the amount
/// changes and nothing is registered again. So after a revote: `keyTail` is unchanged, the key's `nBallots` is
/// unchanged, `bucket` gains no entry, and `uk1.c` is the new amount (`c += amount − prev`), not the sum of both.
///
/// ── Where the expected values come from ──
/// All computed in the test, never read from the implementation:
/// · period key `g = per(R) = (R − U0) / DELTA`,
///   `R = E + 168h·` (`_keyOf`, and the `revealEndAt` passed by `_commitOne`). The test writes both formulas out and
///   calls neither `voting.caseOf(mid).g` nor `Windows.per`: both share a source with the implementation under test
///   (`caseOf`'s `g` is `_keyOf(c.E)`), and two sides with one source would go wrong together and still agree to
///   the wei.
/// · the expected `uk1.c` is the committed amount itself (an input the test chooses).
///
/// ── What a failure looks like ──
/// Every test in this file is a value / state assertion. No inequalities (a rounding-direction mutation slips past
/// them), and no "read path A == read path B". Preconditions are separate tests, marked in their comments as tests
/// that would pass either way.
/// One assertion per test.
contract VotingRevoteRegisterTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    Staking stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address constant V = address(0x901E);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;

    uint256 constant MID = 1;
    uint256 constant MID2 = 2; // another market, whose finality falls on the same period key
    uint40 END;
    uint40 END2;
    uint8 constant N = 3;
    bytes32 constant SALT = keccak256("rv");

    /// Committed amounts: first commit → revote up → revote down. All three differ, to avoid the degenerate
    /// "happen to be equal" case.
    uint96 constant A1 = 4_000e18;
    uint96 constant A2 = 7_000e18;
    uint96 constant A3 = 2_500e18;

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
        END2 = uint40(uint256(END) + 1 hours); // expires one hour later; R2 still falls on the same period key
        markets.setBrief(MID, CREATOR, END, N, uint40(T0));
        markets.setBrief(MID2, CREATOR, END2, N, uint40(T0));

        unrig.transfer(V, 1_000_000e18);
        vm.prank(V);
        unrig.approve(address(stk), type(uint256).max);
        vm.prank(V);
        stk.stake(500_000e18, 0);

        // Both markets' commit phases are open at this moment:
        //   MID : [E+120h, E+144h), now is E+121h
        //   MID2: [E2+120h, E2+144h), now is exactly E2+120h
        vm.warp(uint256(END2) + Windows.B120);
    }

    // ───── Computed in the test: no getter of the implementation is touched ─────

    /// `R = E + 168h·` (168h· = 168 hours)
    function _specR(uint40 e) internal pure returns (uint256) {
        return uint256(e) + 168 hours;
    }

    /// `per(t) = (t − u0) / delta` (t ≥ u0 always holds in this fixture)
    function _specPer(uint256 t) internal view returns (uint32) {
        return uint32((t - U0) / DELTA);
    }

    function _addrOf(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _h(uint256 mid, address v, uint8 opt) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), mid, v, opt, SALT));
    }

    function _commit(uint256 mid, uint8 opt, uint96 amount) internal {
        vm.prank(V);
        voting.commit(mid, _h(mid, V, opt), amount, 0);
    }

    /// First commit, to MID
    function _first() internal {
        _commit(MID, 0, A1);
    }

    // ══════════════ Preconditions (would pass either way) ══════════════

    /// Precondition P1: after the first commit the voter has exactly one key, and it is the `per(E + 168h·)`
    /// computed in the test. This only shows the fixture is not degenerate (the key really was registered, and both
    /// sides compute the same key); it pins no rule.
    function test_premise_first_commit_registers_exactly_one_key() public {
        _first();
        PersonalRaw memory p = stk.personalRaw(V);
        assertEq(uint256(p.keyTail), 1, "precondition: the first commit registered exactly 1 key");
    }

    /// Precondition P2: that key's index is the `per(E + 168h·)` computed in the test.
    function test_premise_the_key_is_the_spec_period_of_E_plus_168h() public {
        _first();
        KeyRaw memory k = stk.keyAt(V, 0);
        assertEq(uint256(k.g), uint256(_specPer(_specR(END))), unicode"precondition: key = per(E + 168h·)");
    }

    /// Precondition P3: the first amount really landed in this key's `c`.
    function test_premise_first_amount_lands_in_key_c() public {
        _first();
        KeyRaw memory k = stk.keyAt(V, 0);
        assertEq(uint256(k.c), uint256(A1), "precondition: the first amount lands in uk1.c");
    }

    // ══════════════ 1. Revote in the same market: no duplicate key registration ══════════════

    /// Test A: after a revote (higher amount + different option) the `keyList` length is unchanged.
    /// `keyList[voter][keyTail++] = g` runs only on `first`, and only when the key has no ballots yet.
    function test_revote_does_not_append_to_keyList() public {
        _first();
        _commit(MID, 1, A2); // commit again on the same mid: different option + higher amount
        PersonalRaw memory p = stk.personalRaw(V);
        assertEq(uint256(p.keyTail), 1, "revote does not register again: keyTail still 1 (registers only on first)");
    }

    /// Test B: after a revote the key's `nBallots` is unchanged: one market is one ballot, not two.
    function test_revote_does_not_add_a_second_ballot_to_the_key() public {
        _first();
        _commit(MID, 1, A2);
        KeyRaw memory k = stk.keyAt(V, 0);
        assertEq(uint256(k.nBallots), 1, "revote does not register again: the key still has 1 ballot");
    }

    /// Test C: after a revote the second `bucket` slot is still empty (the same mid is not stored again).
    function test_revote_does_not_write_a_second_bucket_slot() public {
        _first();
        _commit(MID, 1, A2);
        uint32 g = _specPer(_specR(END));
        assertEq(stk.bucketAt(V, g, 1), 0, "revote does not register again: bucket slot 2 not written");
    }

    /// Test D: after a revote `uk1.c` is the new amount, not the sum of both.
    /// `uk1[voter][g].c += amount − prev`. Here `A1 + A2 = 11000e18`;
    /// an implementation written as `+= amount` fails this test with `11000… != 7000…`.
    function test_key_c_is_the_new_amount_not_the_sum() public {
        _first();
        _commit(MID, 1, A2);
        KeyRaw memory k = stk.keyAt(V, 0);
        assertEq(
            uint256(k.c), uint256(A2), unicode"revote: uk1.c = new amount (c += amount − prev), not the sum of both"
        );
    }

    /// Test E: after a revote the ballot amount is the new amount.
    function test_ballot_amount_is_the_new_amount() public {
        _first();
        _commit(MID, 1, A2);
        BallotRaw memory b = stk.ballotRaw(V, MID);
        assertEq(uint256(b.amount), uint256(A2), "revote: ballot amount = new amount");
    }

    /// Test F: a revote does not touch the ballot's `R`: after the overwrite it keeps the `R` recorded on the first
    /// commit.
    function test_ballot_R_stays_the_one_recorded_at_first_registration() public {
        _first();
        _commit(MID, 1, A2);
        BallotRaw memory b = stk.ballotRaw(V, MID);
        assertEq(uint256(b.R), _specR(END), unicode"revote: R is still the E + 168h· recorded on the first commit");
    }

    /// Test G: on the SovereignVoting side `committed` is also the new amount (`committed − prev + amount`), not the
    /// sum of both.
    function test_voting_committed_is_the_new_amount_not_the_sum() public {
        _first();
        _commit(MID, 1, A2);
        (,,, uint96 committed,) = voting.tallyOf(MID);
        assertEq(uint256(committed), uint256(A2), unicode"revote: committed = committed − prev + amount");
    }

    /// Test H: a revote that changes option must replace the stored hash with the new one (the old hash must not
    /// remain).
    function test_commit_hash_is_replaced_by_the_new_one() public {
        _first();
        _commit(MID, 1, A2);
        assertEq(voting.commitHashOf(MID, V), _h(MID, V, 1), "revote: commitHash replaced by the new option's hash");
    }

    // ══════════════ 2. Downward revote: no new registration either, and c is again the new amount ══════════════

    /// Test I: after a downward revote `keyTail` is still 1.
    function test_downward_revote_does_not_append_to_keyList() public {
        _first();
        _commit(MID, 1, A2);
        _commit(MID, 2, A3); // 7000 → 2500, takes setVoteEscrow's decrease branch
        PersonalRaw memory p = stk.personalRaw(V);
        assertEq(uint256(p.keyTail), 1, "downward revote: keyTail still 1");
    }

    /// Test J: after a downward revote `uk1.c` is the reduced new amount (`c −= prev − amount`).
    function test_downward_revote_key_c_is_the_new_amount() public {
        _first();
        _commit(MID, 1, A2);
        _commit(MID, 2, A3);
        KeyRaw memory k = stk.keyAt(V, 0);
        assertEq(uint256(k.c), uint256(A3), "downward revote: uk1.c = new amount");
    }

    /// Test K: after a downward revote the key still has 1 ballot.
    function test_downward_revote_keeps_one_ballot() public {
        _first();
        _commit(MID, 1, A2);
        _commit(MID, 2, A3);
        KeyRaw memory k = stk.keyAt(V, 0);
        assertEq(uint256(k.nBallots), 1, "downward revote: the key still has 1 ballot");
    }

    // ══════════════ 3. Two markets on the same period key: the key registered once, two ballots ══════════════
    // `if uk1[voter][g].nBallots == 0: keyList[voter][keyTail++] = g`.
    // The second market's ballot attaches to the already-registered key; `keyTail` must not grow.

    /// Precondition P4: the two markets' `R` really fall on the same period key (otherwise the four tests below test
    /// something else).
    function test_premise_two_markets_share_one_period_key() public view {
        assertEq(
            uint256(_specPer(_specR(END))),
            uint256(_specPer(_specR(END2))),
            unicode"precondition: the two markets have the same per(E + 168h·)"
        );
    }

    /// Test L: after committing in the second market `keyTail` is still 1 (the key is registered once).
    function test_second_market_on_the_same_key_does_not_append_to_keyList() public {
        _first();
        _commit(MID2, 0, A1);
        PersonalRaw memory p = stk.personalRaw(V);
        assertEq(uint256(p.keyTail), 1, "same period key: keyList registered only once (the nBallots == 0 check)");
    }

    /// Test M: that key now has 2 ballots.
    function test_second_market_adds_a_second_ballot_to_the_same_key() public {
        _first();
        _commit(MID2, 0, A1);
        KeyRaw memory k = stk.keyAt(V, 0);
        assertEq(uint256(k.nBallots), 2, "same period key: two markets = 2 ballots");
    }

    /// Test N: the second ballot's `bucket` entry holds the second market's id.
    function test_second_market_is_recorded_in_bucket_slot_one() public {
        _first();
        _commit(MID2, 0, A1);
        uint32 g = _specPer(_specR(END));
        assertEq(stk.bucketAt(V, g, 1), MID2, "same period key: bucket slot 2 = the second market id");
    }

    /// Test O: the two markets' amounts add up on the same key (this time it really is a sum: two different ballots).
    /// Pairs with test D: a revote in the same market does not add, different markets do; only pinning both sides
    /// tells them apart.
    function test_two_markets_amounts_add_up_on_the_same_key() public {
        _first();
        _commit(MID2, 0, A1);
        KeyRaw memory k = stk.keyAt(V, 0);
        assertEq(uint256(k.c), uint256(A1) * 2, "same period key: the amounts of two different markets add up");
    }
}
