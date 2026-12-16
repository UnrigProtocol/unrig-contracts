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
import {Windows} from "../../src/lib/Windows.sol";

/// Reusing a salt leaks the superseded vote.
///
/// -- Why this file exists --
///
/// WP Ch.5, "Blind Voting" assumes voters cannot see how others vote, and being able to change or withdraw a
/// commitment during the commit phase protects the very fact that a voter changed their vote. The six tests
/// below show that whether that protection holds is decided not by the contract but by how the salt is
/// chosen: the contract has no mechanism that stops a salt from being reused.
///
/// The mechanism, in three points:
///   (1) The `hash` in `SovereignVoting.commit(mid, hash, amount, maxClassify)` is calldata.
///       Every re-commit is a new transaction, and the old hash stays in the old transaction's calldata
///       forever: `_commitOne` only overwrites storage (`commitHash[mid][voter]`), not chain history.
///   (2) The `salt` in `SovereignVoting.reveal(mid, option, salt)` is calldata too ⟹ revealing publishes the salt.
///   (3) hash = `keccak256(abi.encode(chainid, this, mid, voter, option, salt))` (`SovereignVoting._reveal`).
///       After a reveal, `chainid / this / mid / voter / salt` are all public and only `option` is unknown;
///       it is a `uint8` ⟹ at most 256 keccak calls enumerate it.
///
/// So if the same salt is used before and after changing a vote, anyone can recover the superseded vote
/// as soon as the reveal makes the salt public.
///
/// -- The check does not rely on a formula written here --
///
/// `_hs` looks like a copy of the implementation, but it does not need to be trusted: `P1` reveals with the
/// same `_hs`, and the reveal succeeding (no `HashMismatch` revert) proves `_hs` computes the value the
/// contract computes. If the formula were wrong, `P1` would go red first, and the L1 to L6 results would
/// no longer mean anything.
///
/// -- How failures show up --
///
/// `L1` to `L4` are numeric assertions on the recovery result: the number of enumeration hits and the
/// recovered option. `L5` and `L6` pin two things that are easily mistaken for "already solved".
/// One assertion per test; the precondition is a separate test, marked as passing either way.
///
/// -- A side observation that makes the point better than the argument --
///
/// Every existing commit-reveal test in this repository reuses one hard-coded salt
/// (e.g. `bytes32 constant SALT = keccak256("rv")` in `VotingRevoteRegister.t.sol`).
/// That is not sloppy testing: reuse is simply the default way to write it. A front end built on the same
/// instinct would silently remove this protection.
contract VotingSaltLeakTest is TestBase {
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
    uint256 U0;

    uint256 constant MID = 1;
    uint256 constant MID2 = 2;
    uint40 END;
    uint40 END2;
    uint8 constant N = 3; // valid options are 0..3 (rejected only when `option > c.n`)

    /// The superseded vote and the vote that stands. Both are in 0..N and they differ.
    /// `OPT_OLD` is deliberately nonzero. With 0 it would coincide with a zero-initialized `found`, and
    /// "no hit at all" would also turn `L1`/`L4` green; `_attack` starts `found` at `NOT_FOUND` for the same reason.
    uint8 constant OPT_OLD = 1;
    uint8 constant OPT_NEW = 3;

    /// The reused salt, deliberately written the way the existing tests here do it (one `keccak256("…")` constant).
    bytes32 constant SALT = keccak256("one-salt-for-everything");
    /// Salt for the second commit in the fresh-salt-every-time case.
    bytes32 constant SALT_B = keccak256("fresh-salt-for-the-second-commit");

    /// Sentinel for "no hit". It does not fit in a `uint8` ⟹ it cannot equal any valid option.
    uint256 constant NOT_FOUND = 256;

    uint96 constant A1 = 4_000e18;
    uint96 constant A2 = 7_000e18;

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
        END2 = uint40(uint256(END) + 1 hours);
        markets.setBrief(MID, CREATOR, END, N, uint40(T0));
        markets.setBrief(MID2, CREATOR, END2, N, uint40(T0));

        unrig.transfer(V, 1_000_000e18);
        vm.prank(V);
        unrig.approve(address(stk), type(uint256).max);
        vm.prank(V);
        stk.stake(500_000e18, 0);

        // Both markets are in their commit phase now: MID is at E+121h within [E+120h, E+144h);
        // MID2 is at E2+120h, the left end of [E2+120h, E2+144h).
        vm.warp(uint256(END2) + Windows.B120);
    }

    // ------------------------- Helpers -------------------------

    function _addrOf(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    /// Commit hash. Whether it is computed correctly is proven by `P1` (does the reveal go through), not by
    /// comparing it with the source by eye.
    function _hs(uint256 mid, address v, uint8 opt, bytes32 salt) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), mid, v, opt, salt));
    }

    function _commit(uint256 mid, uint8 opt, bytes32 salt, uint96 amount) internal {
        vm.prank(V);
        voting.commit(mid, _hs(mid, V, opt, salt), amount, 0);
    }

    /// Reveal phase: MID needs ≥ E+144h, MID2 needs ≥ E2+144h. `E2+144h = E+145h` satisfies both
    /// (MID's right end is E+168h, 145h < 168h), so one warp is enough.
    function _warpToReveal() internal {
        vm.warp(uint256(END2) + Windows.B144);
    }

    /// The attacker. Has only a hash copied from the old transaction's calldata, the salt published by the
    /// reveal, and the public `(mid, voter)`. No privileges, no storage reads, no role required.
    ///
    /// Returns the hit count and the last option hit. Enumerates the whole `uint8` range (256 tries):
    /// the attacker does not even need to know `c.n`.
    /// `found` is a `uint256` starting at `NOT_FOUND`, not a zero-initialized `uint8`; otherwise
    /// "no hits" and "hit option 0" would look the same in the assertions.
    function _attack(bytes32 hOld, uint256 mid, address v, bytes32 revealedSalt)
        internal
        view
        returns (uint256 hits, uint256 found)
    {
        found = NOT_FOUND;
        for (uint256 i = 0; i < 256; ++i) {
            if (_hs(mid, v, uint8(i), revealedSalt) == hOld) {
                ++hits;
                found = i;
            }
        }
    }

    // ========== Precondition (would pass either way) ==========

    /// Precondition P1: `_hs` computes the same hash as the contract.
    ///
    /// The proof is not a comparison with the source but getting the contract itself to accept it: commit with
    /// `_hs`'s output, then reveal with the same `(option, salt)`. The fourth check in `SovereignVoting._reveal`
    /// compares `keccak256(abi.encode(…six fields…))` with `commitHash[mid][voter]`, and a mismatch makes
    /// `reveal` revert with `HashMismatch`. The reveal does not revert ⟹ the two values are equal.
    /// This test only shows the fixture is not degenerate; it pins no rule.
    function test_premise_my_hash_is_the_contracts_hash() public {
        _commit(MID, OPT_NEW, SALT, A1);
        _warpToReveal();
        vm.prank(V);
        voting.reveal(MID, OPT_NEW, SALT); // not reverting is the proof
        assertEq(uint256(voting.votesOf(MID, OPT_NEW)), uint256(A1), "P1: the reveal was booked");
    }

    // ========== L1, L2: with a reused salt, the superseded vote can be recovered ==========

    /// L1: same salt before and after changing the vote ⟹ enumeration recovers the superseded vote.
    ///
    /// The recovered value must equal `OPT_OLD` (the superseded one), not `OPT_NEW`
    /// (the only value that is meant to become public).
    function test_salt_reuse_recovers_the_superseded_option() public {
        _commit(MID, OPT_OLD, SALT, A1);

        // This is the value an attacker reads from that transaction's calldata.
        // The test reads it through the getter because storage currently holds exactly that call's argument;
        // the next commit overwrites storage but not the transaction already on chain.
        bytes32 hOld = voting.commitHashOf(MID, V);

        _commit(MID, OPT_NEW, SALT, A2); // change the vote: same salt
        _warpToReveal();
        vm.prank(V);
        voting.reveal(MID, OPT_NEW, SALT); // the salt is public from here on

        (, uint256 found) = _attack(hOld, MID, V, SALT);
        assertEq(found, uint256(OPT_OLD), "L1: the superseded vote was recovered");
    }

    /// L2: the recovery is unique; the attacker does not have to guess among candidates.
    ///
    /// Exactly one of the 256 candidates hits, so what leaks is not "narrowed down to a few possibilities"
    /// but the exact value.
    function test_the_recovery_is_unique_not_a_guess() public {
        _commit(MID, OPT_OLD, SALT, A1);
        bytes32 hOld = voting.commitHashOf(MID, V);
        _commit(MID, OPT_NEW, SALT, A2);
        _warpToReveal();
        vm.prank(V);
        voting.reveal(MID, OPT_NEW, SALT);

        (uint256 hits,) = _attack(hOld, MID, V, SALT);
        assertEq(hits, 1, "L2: exactly one of the 256 candidates hits");
    }

    // ========== L3: with a fresh salt each time, enumeration fails completely ==========

    /// L3: a fresh salt for every commit ⟹ the same enumeration hits nothing.
    ///
    /// The attacker has exactly the same inputs (the old hash plus the salt published by the reveal);
    /// the only difference is that the old commit used `SALT` while the reveal publishes `SALT_B`.
    /// Zero hits ⟹ the unknown in the old hash goes from a uint8 back to a bytes32, and enumeration is infeasible.
    function test_fresh_salt_per_commit_blocks_the_recovery() public {
        _commit(MID, OPT_OLD, SALT, A1);
        bytes32 hOld = voting.commitHashOf(MID, V);
        _commit(MID, OPT_NEW, SALT_B, A2); // change the vote: with a new salt
        _warpToReveal();
        vm.prank(V);
        voting.reveal(MID, OPT_NEW, SALT_B);

        (uint256 hits,) = _attack(hOld, MID, V, SALT_B);
        assertEq(hits, 0, "L3: zero hits after switching to a fresh salt");
    }

    // ========== L4: reuse across markets leaks too; even withdrawing does not protect the vote ==========

    /// L4: one salt used in every market ⟹ a reveal in any market leaks votes withdrawn in other markets.
    ///
    /// This targets a kind of front-end implementation that looks perfectly reasonable: derive the salt once
    /// per user (or per wallet signature) and reuse it everywhere.
    /// Scenario: commit `OPT_OLD` in MID, withdraw it in full (`withdrawCommit`) and never reveal it; later
    /// commit and reveal normally in MID2. `mid` in the hash is public, so an attacker enumerating MID's old
    /// hash with the salt published in MID2 still gets a hit.
    ///
    /// So the required granularity is a fresh salt for every commit, not one per market.
    function test_one_salt_across_markets_leaks_a_withdrawn_vote() public {
        _commit(MID, OPT_OLD, SALT, A1);
        bytes32 hOld = voting.commitHashOf(MID, V);

        vm.prank(V);
        voting.withdrawCommit(MID); // withdrawn: this vote was never revealed and never will be

        _commit(MID2, OPT_NEW, SALT, A2); // another market, same salt
        _warpToReveal();
        vm.prank(V);
        voting.reveal(MID2, OPT_NEW, SALT); // salt made public in MID2

        // Uniqueness is not re-checked here: `L2` already pins it, and the argument is the same (no keccak collisions).
        (, uint256 found) = _attack(hOld, MID, V, SALT);
        assertEq(found, uint256(OPT_OLD), "L4: the withdrawn vote was recovered");
    }

    // ========== L5, L6: two things that look already solved, pinned ==========

    /// L5: `withdrawCommit` really does delete the on-chain hash, and that does not solve the problem.
    ///
    /// `SovereignVoting.withdrawCommit` does `delete commitHash[mid][msg.sender]`.
    /// This test pins that fact (`commitHashOf` goes to zero); its point lies in `L4`, which shows the old
    /// vote can still be recovered after the delete ⟹ the leak surface is calldata, not storage.
    function test_withdraw_clears_onchain_hash_which_is_not_the_leak_surface() public {
        _commit(MID, OPT_OLD, SALT, A1);
        vm.prank(V);
        voting.withdrawCommit(MID);
        assertEq(voting.commitHashOf(MID, V), bytes32(0), "L5: on-chain hash deleted (yet L4 still recovers)");
    }

    /// L6: re-committing overwrites storage; the contract cannot see that a vote was changed, so it has no
    /// way to police the salt.
    ///
    /// After a re-commit `commitHashOf` holds only the new value: the contract keeps no old hash, so it cannot
    /// compare whether this salt is the same as last time. ⟹ Whether a salt is reused can only be decided by the
    /// front end or the user.
    function test_recommit_overwrites_so_the_contract_cannot_police_salt() public {
        _commit(MID, OPT_OLD, SALT, A1);
        _commit(MID, OPT_NEW, SALT_B, A2);
        assertEq(voting.commitHashOf(MID, V), _hs(MID, V, OPT_NEW, SALT_B), "L6: only the new hash remains on chain");
    }
}
