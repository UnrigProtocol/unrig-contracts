// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {MarketsStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {Outcome} from "../../src/Outcome.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";
import {Windows} from "../../src/lib/Windows.sol";
import {KeyRaw} from "../../src/interfaces/UnrigTypes.sol";
import {InsufficientUnlocked} from "../../src/interfaces/UnrigErrors.sol";

/// Reverts on any selector.
contract ExitAdmin {
    fallback() external payable {
        revert("admin: unexpected selector");
    }
}

/// The principal-exit error `InsufficientUnlocked` and its arguments.
///
/// ───── What this file covers ─────
/// (1): `InsufficientUnlocked`, raised by `StakingPersonal.unstake`.
/// Also:
///   · (2) `free == stake − lockedUpper`, computed independently; when `lockedUpper > stake`, `free == 0` with no
///     underflow.
///
/// ───── Where the expected values come from ─────
/// The two commit amounts `A1` and `A2` are constants set by this test, so
///   `Σc  = A1 + A2`
///   `free = STAKE − (A1 + A2)`                     (unclassified key: `coef = c − X − 0 = c`)
/// Neither number is read from any view. After classification `_lockedUpper` drops to `A2`
/// (`coef = c − X − W`, and the winning ballot removes `W == A1`).
///
/// ───── One assertion per test ─────
/// Each of the three error arguments gets its own test (a low-level call returns the revert data and the test
/// decodes it, so each argument is a separate numeric assertion rather than all packed into one `expectRevert`);
/// one more test pins the selector itself with a full `expectRevert(specific error + three arguments)`.
contract ExitPrincipalTest is TestBase {
    ExitAdmin admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address constant U = address(0x8501);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;
    uint40 END;
    bytes32 constant SALT = keccak256("w10");

    /// The three numbers set by the fixture; every expected value is computed from them
    uint96 constant STAKE = 1_000_000e18;
    uint96 constant A1 = 100_000e18; // mid 1: revealed → classified as WIN (`k1.W += a`)
    uint96 constant A2 = 50_000e18; // mid 2: never revealed → counted as a loss (goes into neither `W` nor `X`)
    uint256 constant SUMC = uint256(A1) + uint256(A2); // = Σc = 150,000e18
    uint256 constant FREE_EXP = uint256(STAKE) - SUMC; // = 850,000e18

    /// Classification happens at this time
    uint256 T_CLASSIFY;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new ExitAdmin();
        markets = new MarketsStub();
        unrig = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0 = new ERC20Mock("DAI", "DAI", 18);
        a1 = new ERC20Mock("WETH", "WETH", 18);

        address predicted = _addr(address(this), vm.getNonce(address(this)) + 2);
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
        assertEq(address(voting), predicted, "voting");

        END = uint40(T0 + 1 days);
        // Both markets have the same endTime ⇒ same R ⇒ same period key g, so both ballots sit on one key
        markets.setBrief(1, CREATOR, END, 3, uint40(T0));
        markets.setBrief(2, CREATOR, END, 3, uint40(T0));

        unrig.transfer(U, 2_000_000e18);
        vm.startPrank(U);
        unrig.approve(address(stk), type(uint256).max);
        stk.stake(STAKE, 0);
        vm.stopPrank();

        T_CLASSIFY = uint256(END) + Windows.B168 + 3 * DELTA;

        // Inject and advance so the later settlement has something to settle
        vm.warp(T0 + 80 hours);
        a0.mint(address(stk), 3_000e18);
        stk.inject(address(a0));
        stk.advance(type(uint32).max);

        // Commit two ballots (same key)
        vm.warp(uint256(END) + Windows.B120);
        stk.advance(type(uint32).max);
        vm.prank(U);
        voting.commit(1, _h(1), A1, 0);
        vm.prank(U);
        voting.commit(2, _h(2), A2, 0);
    }

    function _h(uint256 mid) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), mid, U, uint8(1), SALT));
    }

    function _addr(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    /// Reveals mid 1 (sole voter, so it wins → WIN), leaves mid 2 unrevealed (counted as a loss), then classifies
    /// both. After classification the key has `ready == true`, `W == A1` (the winning amount) and `X == 0` (the
    /// unrevealed ballot counts as a loss and does not take the `st == 4` branch), so `_lockedUpper`'s
    /// `coef = c − X − W == A2`.
    function _stageClassified() internal {
        vm.warp(uint256(END) + Windows.B144);
        vm.prank(U);
        voting.reveal(1, 1, SALT);

        vm.warp(T_CLASSIFY);
        stk.advance(type(uint32).max);
        stk.classifyBallots(U, type(uint32).max);
    }

    /// Classifies only one ballot: reveals mid 1 (sole voter → WIN), then `classifyBallots(U, 1)`.
    /// The target state is `W > 0` with `ready == false`; `_stageClassified` above covers the other case,
    /// both classified and `ready == true`.
    function _stagePartial() internal {
        vm.warp(uint256(END) + Windows.B144);
        vm.prank(U);
        voting.reveal(1, 1, SALT);

        vm.warp(T_CLASSIFY);
        stk.advance(type(uint32).max);
        stk.classifyBallots(U, 1); // budget of one ballot
    }

    /// Probe: with a budget of 1, which ballot is classified first? (This test lays the state out to inspect;
    /// the assertions record the observed values, so a wrong value fails at once instead of slipping through.)
    function test_premise_partial_classify_leaves_W_positive_and_not_ready() public {
        _stagePartial();
        KeyRaw memory r = stk.keyAt(U, 0);
        assertEq(uint256(r.nBallots), 2, "precondition: two ballots on the key");
        assertEq(uint256(r.nDone), 1, "precondition: only one classified");
        assertFalse(r.ready, "target state: key not ready yet");
        assertEq(uint256(r.W), uint256(A1), "target state: the classified ballot voted correctly, W == A1");
        assertEq(uint256(r.X), 0, "precondition: X is still 0");
    }

    // ══════════════════ Preconditions (would pass either way) ══════════════════

    /// The fixture really puts both ballots on one key, with exactly the two constant amounts.
    /// If this fails, `SUMC` and `FREE_EXP` below are meaningless.
    function test_premise_both_ballots_sit_on_one_key_with_the_expected_amounts() public view {
        uint32 tail = stk.xAcct2(U);
        assertEq(uint256(tail), 1, "precondition: both ballots occupy a single period key");
        KeyRaw memory r = stk.keyAt(U, 0);
        assertEq(uint256(r.nBallots), 2, "precondition: two ballots on this key");
        assertEq(uint256(r.c), SUMC, "precondition: committed total on the key c == A1 + A2");
        assertEq(uint256(stk.stakeOf(U)), uint256(STAKE), "precondition: staked amount is STAKE");
    }

    /// Before classification `lockedUpper == Σc` (`coef = c − 0 − 0`),
    /// so the expected `free = STAKE − Σc` holds.
    function test_premise_before_classification_lockedUpper_equals_sum_c() public view {
        uint40 t = uint40(block.timestamp);
        assertEq(stk.xLockedUpper(U, t), SUMC, unicode"precondition: unclassified key, lockedUpper == Σc");
    }

    /// After classification `lockedUpper` drops to `A2` (the winning ballot removes `W`).
    function test_premise_after_classification_lockedUpper_drops_to_A2() public {
        _stageClassified();
        uint40 t = uint40(block.timestamp);
        assertEq(stk.xLockedUpper(U, t), uint256(A2), unicode"precondition: lockedUpper = c − X − W = A2");
        KeyRaw memory r = stk.keyAt(U, 0);
        assertTrue(r.ready, "precondition: both classified, key is ready");
        assertEq(uint256(r.W), uint256(A1), "precondition: the revealed ballot is recorded as winning amount W == A1");
        assertEq(uint256(r.X), 0, "precondition: the unrevealed ballot is a loss, not X (coef only subtracts W)");
    }

    // ══════════════════ (1) `InsufficientUnlocked` from `unstake` ══════════════════

    /// (1) Full revert data: the error and all three arguments matched at once (`StakingPersonal.unstake`).
    /// `vm.expectRevert` with the specific error and all its arguments pins the exact branch.
    /// All three numbers are computed from the fixture constants: `amount = FREE_EXP + 1`, `free = FREE_EXP`,
    /// `locked = Σc`.
    function test_unstake_over_free_reverts_with_InsufficientUnlocked() public {
        vm.expectRevert(abi.encodeWithSelector(InsufficientUnlocked.selector, uint256(FREE_EXP + 1), FREE_EXP, SUMC));
        vm.prank(U);
        stk.unstake(uint96(FREE_EXP + 1), type(uint32).max);
    }

    /// (2) The first argument `amount` reports the requested amount, not the capped `free`.
    /// Echoing the requested amount is the frontend's only clue to what went wrong; if it reported `free`, the
    /// user would see "you asked for 850,000 but only 850,000 is available".
    function test_InsufficientUnlocked_first_arg_is_the_requested_amount() public {
        assertEq(_revertWord(_failUnstake(uint96(FREE_EXP + 1)), 0), FREE_EXP + 1, "arg 1 = requested amount");
    }

    /// (3) The second argument `free` == `stake − lockedUpper`, computed independently from the fixture constants.
    function test_InsufficientUnlocked_second_arg_is_stake_minus_lockedUpper() public {
        assertEq(_revertWord(_failUnstake(uint96(FREE_EXP + 1)), 1), FREE_EXP, unicode"arg 2 = STAKE − Σc");
    }

    /// (4) The third argument `locked` == `lockedUpper` (unclassified in this fixture, so equal to Σc).
    function test_InsufficientUnlocked_third_arg_is_lockedUpper() public {
        assertEq(_revertWord(_failUnstake(uint96(FREE_EXP + 1)), 2), SUMC, unicode"arg 3 = lockedUpper = Σc");
    }

    // ══════════════ Unstake boundary when a key has a winning amount but is not yet ready ══════════════
    //
    // Tests (1) to (5) run with no ballot classified (the comment on (4) says so: "unclassified in this fixture,
    // so equal to Σc"). In that state `W == 0`, so `c − X − W` and `c − X` are the same number, and the three
    // mutations below are all invisible to that group:
    //
    //   · `_coef` drops the `ready ? W : 0` condition ⇒ always subtracts W
    //   · `_lockedUpper` uses `c − X − W` in its inner sum
    //   · `unstake` uses `_lockedQ` instead of `_lockedUpper` (`_lockedQ` is already `c − X − W`)
    //
    // All three come down to the same thing: once a key has a winning amount but is not yet ready, they release
    // `W` worth of stake too early. The user can then unstake tokens that should stay locked before the ballots
    // are final, and if a vote is later judged incorrect the lock penalty can no longer reach them.
    //
    // `lockedUpper` uses `coef = c − X − (ready ? W : 0)`: it only credits the winning amount once the key is
    // ready. The always-subtract-W form in `lockedQ` is for the voting allowance; the two differ, and this group
    // pins that difference.

    /// Pinning test. While `!ready`, `lockedUpper` must be the full `Σc`;
    /// it must not subtract `W` early.
    function test_lockedUpper_ignores_W_until_the_key_is_ready() public {
        _stagePartial();
        uint40 t = uint40(block.timestamp);

        KeyRaw memory r = stk.keyAt(U, 0);
        assertFalse(r.ready, "precondition: key not ready yet");
        assertTrue(
            uint256(r.W) > 0, "non-degenerate: a winning amount exists; with W == 0 both forms give the same value"
        );
        assertEq(uint256(r.W), uint256(A1), "precondition: the winning amount is A1");

        assertEq(stk.xLockedUpper(U, t), SUMC, unicode"pin: not ready ⇒ coef = c − X, full amount held");
        assertTrue(
            SUMC - uint256(A2) == uint256(A1), "the two forms differ by exactly W; that is what the test detects"
        );
    }

    /// Pinning test.
    /// The unstake boundary uses `lockedUpper`; all three mutations make it smaller by `W`, so this call would not
    /// be blocked when it should be.
    function test_unstake_boundary_holds_while_the_key_is_not_ready() public {
        _stagePartial();

        vm.expectRevert(abi.encodeWithSelector(InsufficientUnlocked.selector, uint256(FREE_EXP + 1), FREE_EXP, SUMC));
        vm.prank(U);
        stk.unstake(uint96(FREE_EXP + 1), 0);
    }

    /// Positive control: in the same state, unstaking exactly `free` must succeed and leave exactly the full `Σc`
    /// staked. Without it, a boundary that blocks everything would also make the previous test pass.
    function test_unstake_exactly_free_still_succeeds_while_not_ready() public {
        _stagePartial();
        vm.prank(U);
        stk.unstake(uint96(FREE_EXP), 0);
        assertEq(stk.stakeOf(U), SUMC, "positive control: after unstaking free, exactly the full held amount remains");
    }

    /// (5) Positive control: unstaking exactly `free` must succeed and leave exactly `Σc` staked (the boundary is
    /// `>`, not `>=`). Without this test, writing the check in `unstake` as `if (amount >= free)` would also pass.
    function test_unstake_exactly_free_succeeds_and_leaves_exactly_the_locked_part() public {
        vm.prank(U);
        stk.unstake(uint96(FREE_EXP), type(uint32).max);
        assertEq(stk.stakeOf(U), SUMC, unicode"after unstaking free, exactly the held Σc remains staked");
    }

    /// (6) When `lockedUpper > stake`, `free` saturates to 0 instead of underflowing (the saturating subtraction in
    /// `unstake`). Push the stake below Σc (`xSetAcct1`, simulating the real path "lock ended, only partly
    /// classified"; see `CrossLedger.t.sol::test_unready_key_after_lockend_without_liquidation`), then unstake
    /// 1 wei: it must be the custom error `InsufficientUnlocked(1, 0, Σc)`, not an arithmetic-underflow panic
    /// from `stake − lockedUpper`.
    function test_free_saturates_to_zero_when_locked_exceeds_stake() public {
        (, uint40 lastAt) = stk.xAcct1(U);
        stk.xSetAcct1(U, uint96(SUMC / 2), lastAt);
        vm.expectRevert(abi.encodeWithSelector(InsufficientUnlocked.selector, uint256(1), uint256(0), SUMC));
        vm.prank(U);
        stk.unstake(1, type(uint32).max);
    }

    // ═════════════════════ Helpers ═════════════════════

    /// Calls `unstake` at low level, requires it to fail, and returns the raw revert data for the test to decode.
    function _failUnstake(uint96 amount) internal returns (bytes memory d) {
        bool ok;
        vm.prank(U);
        (ok, d) = address(stk).call(abi.encodeWithSignature("unstake(uint96,uint32)", amount, type(uint32).max));
        assertFalse(ok, "this call should fail");
        assertEq(uint256(d.length), 4 + 3 * 32, "revert data = selector + three arguments");
        bytes4 sel;
        assembly {
            sel := mload(add(d, 0x20))
        }
        assertEq(bytes32(sel), bytes32(InsufficientUnlocked.selector), "error is InsufficientUnlocked");
    }

    function _revertWord(bytes memory d, uint256 i) internal pure returns (uint256 v) {
        uint256 off = 0x24 + i * 32;
        assembly {
            v := mload(add(d, off))
        }
    }
}
