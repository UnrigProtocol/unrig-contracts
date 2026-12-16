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
import {KeyRaw, PersonalRaw} from "../../src/interfaces/UnrigTypes.sol";

/// When the classification budget runs out, the key list's head pointer must stay at `h`; it must not jump to the
/// current `j`.
///
/// In `StakingPersonal._classifyMatured`, `h` is the head pointer and advances only when `j == h` and that key is
/// ready (the `h = j + 1` line). When the budget is exhausted, the function writes `h` to `unreadyHead`. Writing
/// `j` instead would skip, in one go, every key between `h` and `j` that has not been fully processed.
///
/// Consequence: the skipped keys are never classified ⇒ the `100·W` top-up in `_classifyApply` never happens
/// (the user is underpaid), `_dbSum` keeps deducting at the full `coef` (underpaid a second time), an extra `W`
/// stays locked throughout the lock window, and the key drops out of `Lens.classifyPending`.
/// (A permanently stuck `held` would need another `ready ∧ W>0` key with the stake pushed down to the lock floor;
/// not covered here.)
///
/// ===== To get `j > h`, the two keys must mature out of order =====
///
/// `h` stays put only when the key at index `h` is not finished this round. The cleanest way to get that is for
/// it to be not yet matured (`_bnd(g) > nowTs || minPendingR > nowTs` ⇒ `continue`, `h` unchanged) while the key
/// at index `h+1` has matured. That is: the market committed to first matures later.
///
/// Timeline worked back from `R = E + 168h`, `g = per(R)`:
///   `R_B = bnd(K) + 18h` (key `g_B = K`), `R_A = bnd(K) + 30h` (key `g_A = K + 1`)
///   ⇒ `E_A = E_B + 12h`; commit windows A `[E_B+132h, E_B+156h)`, B `[E_B+120h, E_B+144h)`
///   ⇒ the overlap `[E_B+132h, E_B+144h)` is non-empty; A is committed first and B second,
///     so keyList = [matures late, matures early].
///   Probe at `R_B + 1h`: index 0 not matured yet, index 1 matured.
///
/// The stake must come at least 72 hours before the first commit (the lookback in WP Ch.5, "Voting Eligibility
/// and Allowance"; `StakingPersonal._quota` takes `hist = _balBefore(voter, Windows.lookback(nowTs))`, i.e.
/// `nowTs − 72h`, and `_balBefore` is strictly less-than). Staking 20h before the commit would make the first
/// commit revert with `VoteQuotaExceeded`.
contract ClassifyHeadTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address constant U = address(0xB0B);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    bytes32 constant SALT = keccak256("classify-head");

    uint96 constant STAKE = 1_000_000e18;
    uint96 constant AMT_A = 100_000e18; // exactly the available allowance, 10% of the stake
    uint96 constant AMT_B = 50_000e18; // second commit: within (S − 100,000)/10 = 90,000

    uint256 U0;
    uint256 K; // period index containing R_B
    uint256 RB; // = bnd(K) + 18h
    uint256 RA; // = bnd(K) + 30h = bnd(K+1) + 6h
    uint256 EB; // = RB − 168h
    uint256 EA; // = RA − 168h = EB + 12h

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        K = (T0 - U0) / DELTA + 30; // far enough out that both E are after T0
        RB = U0 + K * DELTA + 18 hours;
        RA = U0 + K * DELTA + 30 hours;
        EB = RB - 168 hours;
        EA = RA - 168 hours;

        vm.warp(T0);
        admin = new AdminStub();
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

        // mid 1 = A, expires later; mid 2 = B, expires earlier
        markets.setBrief(1, CREATOR, uint40(EA), 3, uint40(T0));
        markets.setBrief(2, CREATOR, uint40(EB), 3, uint40(T0));

        unrig.transfer(U, uint256(STAKE) * 2);
        vm.prank(U);
        unrig.approve(address(stk), type(uint256).max);
    }

    function _addr(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _h(uint256 mid) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), mid, U, uint8(1), SALT));
    }

    /// Stake (80 hours before the first commit) → commit A, which expires later → then commit B, which expires earlier
    function _stageTwoKeysOutOfOrder() internal {
        vm.warp(EB + 53 hours); // first commit is at EB+133h, 80h later > 72h
        vm.prank(U);
        stk.stake(STAKE, 0);

        vm.warp(EB + 133 hours); // inside A's commit window [EB+132h, EB+156h)
        vm.prank(U);
        voting.commit(1, _h(1), AMT_A, 0);

        vm.warp(EB + 134 hours); // still inside B's commit window [EB+120h, EB+144h)
        vm.prank(U);
        voting.commit(2, _h(2), AMT_B, 0);
    }

    // ==============================================================

    /// Precondition test: the two keys really do mature out of order, with the one committed first maturing later.
    /// If this test fails, the two tests below mean nothing.
    function test_premise_the_two_keys_mature_out_of_order() public {
        _stageTwoKeysOutOfOrder();

        PersonalRaw memory p = stk.personalRaw(U);
        assertEq(uint256(p.keyTail), 2, "precondition: two keys, not merged into one");
        assertEq(uint256(p.unreadyHead), 0, "precondition: head pointer is still at 0");

        KeyRaw memory k0 = stk.keyAt(U, 0);
        KeyRaw memory k1 = stk.keyAt(U, 1);
        assertEq(uint256(k0.g), (RA - U0) / DELTA, "index 0 = A, committed first, key per(R_A)");
        assertEq(uint256(k1.g), (RB - U0) / DELTA, "index 1 = B, committed second, key per(R_B)");
        assertTrue(k0.g > k1.g, unicode"out of order: index 0 has the larger key index ⇒ it matures later");
        assertEq(uint256(k0.c), uint256(AMT_A), "precondition: A's committed amount");
        assertEq(uint256(k1.c), uint256(AMT_B), "precondition: B's committed amount");
        assertTrue(AMT_A != AMT_B, "non-degenerate: the two amounts differ");
    }

    /// Pinning test: when the budget runs out, the head pointer must stay at `h`, not jump to `j`.
    ///
    /// Probe at `R_B + 1h`: index 0 (key `K+1`) has not matured ⇒ `continue`, `h` unchanged;
    /// index 1 (key `K`) has matured ⇒ enters the inner loop, `used(0) == budget(0)` ⇒ the budget-exhausted
    /// branch fires immediately. The contract writes `h = 0`; writing `j = 1` would skip the index-0 key for good.
    function test_budget_exhausted_leaves_the_head_where_it_was() public {
        _stageTwoKeysOutOfOrder();

        vm.warp(RB + 1 hours);
        stk.advance(type(uint32).max);

        // Non-degenerate: at this moment one key has matured and the other has not
        KeyRaw memory k0 = stk.keyAt(U, 0);
        KeyRaw memory k1 = stk.keyAt(U, 1);
        assertTrue(U0 + uint256(k0.g) * DELTA > block.timestamp, "non-degenerate: the index-0 key has not matured");
        assertTrue(U0 + uint256(k1.g) * DELTA <= block.timestamp, "non-degenerate: the index-1 key has matured");
        assertTrue(uint256(k1.minPendingR) <= block.timestamp, "non-degenerate: the index-1 ballot has matured too");

        (bool more,) = stk.classifyBallots(U, 0); // budget 0 ⇒ exhausted at the first candidate
        assertTrue(more, "precondition: returns more because the budget ran out");

        assertEq(
            uint256(stk.personalRaw(U).unreadyHead),
            0,
            "pin: an exhausted budget must stop at h, not jump to j; a skipped key would never be classified"
        );
    }

    /// Pinning test: if the head pointer skips past a key, that key is never classified, even after it matures.
    /// The previous test pins the pointer itself; this one pins what a wrong pointer does. Without it, an
    /// off-by-one such as writing `h + 1` in the budget-exhausted branch could slip past the previous test.
    function test_a_skipped_key_still_gets_classified_later() public {
        _stageTwoKeysOutOfOrder();

        vm.warp(RB + 1 hours);
        stk.advance(type(uint32).max);
        stk.classifyBallots(U, 0); // this call writes the head pointer

        // Move past the maturity of both keys and give a full budget
        vm.warp(RA + 1 hours);
        stk.advance(type(uint32).max);
        stk.classifyBallots(U, type(uint32).max);

        KeyRaw memory k0 = stk.keyAt(U, 0);
        assertEq(uint256(k0.nDone), uint256(k0.nBallots), "pin: the index-0 key is eventually fully classified");
        assertTrue(k0.ready, "pin: it is ready; had the head pointer skipped it, this would stay false forever");
        assertEq(uint256(stk.keyAt(U, 1).nDone), uint256(stk.keyAt(U, 1).nBallots), "index 1 is fully classified too");
    }
}
