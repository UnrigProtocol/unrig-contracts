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
import {PayOut} from "../../src/interfaces/UnrigTypes.sol";

/// Two fund-flow invariants:
///
/// I8 (after every staker is settled and all ballots are classified):
///   `Σ⌊owed/P⌋ + Σ⌊poolOwed/P⌋ + unreleased injections and re-injections + carry/P ≤ balance`
///   "unreleased" = total scheduled for release (tail `s0` of the injection table + tail `s0` of the re-injection
///   table) − the release prefix sum up to `nowTs`.
///
/// First half of S′ (at any time): `Σ paid + Σ⌊owed/P⌋ + Σ⌊poolOwed/P⌋ ≤ flow.injected`.
///   (The second half, "balance + paidOut ≥ injected", is already in GlobalInvariants.)
///
/// Both are safety bounds that can only err toward paying less: the money held by the contract always covers every
/// recorded debt. The timelines deliberately set up two situations that can upset the books: "a gap with nobody
/// staked → the orphaned release is re-injected" and "claim once, then keep accruing".
contract FundFlowInvariantsTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address[3] V = [address(0x8801), address(0x8802), address(0x8803)];

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 constant P = 1e18;
    uint256 U0;
    bytes32 constant SALT = keccak256("i8s");

    /// How many times the checks actually ran (guards against the test running empty)
    uint256 internal ran;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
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

        for (uint256 i = 0; i < V.length; ++i) {
            unrig.transfer(V[i], 3_000_000e18);
            vm.prank(V[i]);
            unrig.approve(address(stk), type(uint256).max);
        }
    }

    function _addr(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _inject(uint256 amt0, uint256 amt1) internal {
        if (amt0 != 0) {
            a0.mint(address(stk), amt0);
            stk.inject(address(a0));
        }
        if (amt1 != 0) {
            a1.mint(address(stk), amt1);
            stk.inject(address(a1));
        }
    }

    function _bal(uint256 a) internal view returns (uint256) {
        return a == 0 ? a0.balanceOf(address(stk)) : a1.balanceOf(address(stk));
    }

    // ───── The two invariants ─────

    /// Settle everyone and classify everything, then check I8 (once per asset)
    function _checkI8(string memory tag) internal {
        for (uint256 i = 0; i < V.length; ++i) {
            stk.classifyBallots(V[i], type(uint32).max);
        }
        stk.advance(type(uint32).max);
        uint256[2] memory aNow = stk.xSync();
        for (uint256 i = 0; i < V.length; ++i) {
            stk.xSettle(V[i], aNow, uint40(block.timestamp));
        }

        // Take both `carry` and `orphan` as of the settlement time: the stored `carry` only reaches the last boundary,
        // while the release after that boundary is already folded into `aNow`, so the stored one would count it twice.
        // `orphan` is the release after the boundary while total stake was 0: it has no owner and is not in the
        // re-injection table yet, so it gets its own term; when `cut.D != 0` it is 0 anyway, so adding it is harmless.
        (, uint256[2] memory carryN, uint256[2] memory orphan) = stk.xAccNow();
        for (uint256 a = 0; a < 2; ++a) {
            uint256 lhs = _owedSum(a) + _poolSum(a) + _unreleased(a) + carryN[a] / P;
            assertLe(lhs, _bal(a), string.concat(tag, " I8 asset", _u(a)));
            // Tighter than I8's ≤: with the not-yet-re-injected orphan added, it is an exact equality.
            // Pinning the equality shows the ≤ above is not slack: one missing wei fails it.
            assertEq(lhs + orphan[a], _bal(a), string.concat(tag, " I8 equality asset", _u(a)));
        }
        ran += 1;
    }

    /// First half of S′: checked at any time, no settlement needed first
    function _checkS(string memory tag) internal view {
        for (uint256 a = 0; a < 2; ++a) {
            (uint128 injected, uint128 paidOut) = stk.xFlow(a);
            uint256 lhs = uint256(paidOut) + _owedSum(a) + _poolSum(a);
            assertLe(lhs, uint256(injected), string.concat(tag, " S' asset", _u(a)));
        }
    }

    function _owedSum(uint256 a) internal view returns (uint256 s) {
        for (uint256 i = 0; i < V.length; ++i) {
            (uint256 o0, uint256 o1) = stk.xOwed(V[i]);
            s += (a == 0 ? o0 : o1) / P;
        }
    }

    function _poolSum(uint256 a) internal view returns (uint256 s) {
        for (uint256 i = 0; i < V.length; ++i) {
            (uint256 q0, uint256 q1) = stk.xPoolOwed(V[i]);
            s += (a == 0 ? q0 : q1) / P;
        }
    }

    /// Total scheduled for release − the release prefix sum up to now
    function _unreleased(uint256 a) internal view returns (uint256) {
        uint256 sched = stk.xSchedTotal(a);
        uint256 rel = stk.xRel(a);
        assertLe(rel, sched, "release prefix sum must not exceed the total scheduled");
        return sched - rel;
    }

    function _both(string memory tag) internal {
        _checkS(tag);
        _checkI8(tag);
    }

    // ══════════════ Tests ══════════════

    /// Plain timeline with stakes, injections and claims
    function test_fund_flow_on_a_plain_timeline() public {
        vm.warp(T0 + 10 hours);
        vm.prank(V[0]);
        stk.stake(1_000_000e18, 0);
        vm.prank(V[1]);
        stk.stake(500_000e18, 0);
        _inject(10_000e18, 3e18);
        _both("after inject");

        for (uint256 d = 1; d <= 12; ++d) {
            vm.warp(T0 + 10 hours + d * DELTA);
            stk.advance(type(uint32).max);
            if (d % 3 == 0) _inject(2_000e18, 1e18);
            if (d % 4 == 0) {
                vm.prank(V[0]);
                stk.claimReward(PayOut(false, false), type(uint32).max);
            }
            if (d == 6) {
                vm.prank(V[2]);
                stk.stake(750_000e18, type(uint32).max);
            }
            if (d == 9) {
                vm.prank(V[1]);
                stk.unstake(200_000e18, type(uint32).max);
            }
            _both(string.concat("d", _u(d)));
        }
        assertGe(ran, 5, "checked for at least a few rounds");

        // Positive control: this timeline really has nonzero owed and nonzero paid amounts, so neither inequality
        // is just 0 ≤ 0
        (, uint128 paidOut) = stk.xFlow(0);
        assertTrue(paidOut > 0, "something was actually paid out");
        assertTrue(_owedSum(0) + _poolSum(0) > 0, "something is actually still unclaimed");
    }

    /// Zero-stake gap: boundaries are flagged only by votes (`_escrowG` calls `_setFlag`; `inject` does not flag),
    /// so "the release for periods with nobody staked becomes an orphan and is re-injected" only happens at a
    /// flagged boundary. This test builds that combination: someone has voted (the boundary is flagged), but when
    /// the boundary is reached total stake is already 0, so `_accTo` takes the `d == 0` branch and the whole release
    /// goes to `_appendRec` as an orphan, lengthening the re-injection table. A longer re-injection table is where
    /// the "unreleased" term is easiest to get wrong, which is exactly what I8 checks.
    function test_fund_flow_across_a_zero_stake_boundary() public {
        vm.prank(V[0]);
        stk.stake(1_000_000e18, 0);
        vm.warp(T0 + 10 hours);
        _inject(8_000e18, 2e18);
        _both("after inject");

        // Cast a vote: this is the step that flags the two boundaries g+1 and g+1+M
        uint256 nowTs = T0 + 80 hours;
        vm.warp(nowTs);
        stk.advance(type(uint32).max);
        markets.setBrief(1, CREATOR, uint40(nowTs - 121 hours), 3, uint40(nowTs - 200 hours));
        uint256 q = _quota(V[0], 1);
        assertTrue(q > 0, "precondition: there is an allowance, so the vote can be cast");
        vm.prank(V[0]);
        voting.commit(1, _h(1, V[0], 1), uint96(q), 0);

        vm.warp(nowTs + DELTA);
        stk.advance(type(uint32).max);
        vm.prank(V[0]);
        voting.reveal(1, 1, SALT);
        _both("after reveal");

        // After R and before the key's start: classify first (releasing the allowance lock), then unstake everything
        uint32 g = uint32(Windows.per(uint256(uint40(nowTs - 121 hours)) + Windows.B168, U0));
        vm.warp(nowTs + 48 hours);
        stk.advance(type(uint32).max);
        stk.classifyBallots(V[0], type(uint32).max);
        (,, uint8 started) = stk.xKeyC(g);
        assertEq(started, 0, "precondition: the key's start has not been processed yet");

        uint96 all = uint96(stk.stakeOf(V[0])); // read it first: calling it inside the argument would use up the prank
        vm.prank(V[0]);
        stk.unstake(all, type(uint32).max);
        assertEq(stk.stakeOf(V[0]), 0, "total stake is zero");
        assertEq(uint256(stk.xCutD()), 0, "precondition: cut.D really is 0, so the orphan branch is taken");
        _both("after zeroing");

        uint256 schedBefore = stk.xSchedTotal(0);

        // Cross the flagged boundary at the key's start
        vm.warp(nowTs + 5 * DELTA);
        stk.advance(type(uint32).max);
        _both("past key start");
        assertTrue(
            stk.xSchedTotal(0) > schedBefore, "the orphan really was re-injected (re-injection table tail s0 grew)"
        );

        // Someone stakes again; run on past the key's end
        vm.prank(V[1]);
        stk.stake(600_000e18, type(uint32).max);
        for (uint256 d = 6; d <= 40; d += 4) {
            vm.warp(nowTs + d * DELTA);
            stk.advance(type(uint32).max);
            if (d == 14) _inject(1_000e18, 0);
            if (d == 22) {
                vm.prank(V[1]);
                stk.claimReward(PayOut(false, false), type(uint32).max);
            }
            _both(string.concat("z", _u(d)));
        }
    }

    /// Timeline with votes and boosts: check again with `poolOwed` (the pending debt to the pool) actually nonzero
    function test_fund_flow_with_boost_and_poolOwed() public {
        // Must stake at T0: the 72-hour lookback point is `nowTs − 72h`; staking after it gives an allowance of 0
        for (uint256 i = 0; i < V.length; ++i) {
            vm.prank(V[i]);
            stk.stake(uint96(500_000e18 * (i + 1)), 0);
        }
        vm.warp(T0 + 10 hours);
        _inject(20_000e18, 5e18);

        uint256 nowTs = T0 + 80 hours;
        vm.warp(nowTs);
        stk.advance(type(uint32).max);
        markets.setBrief(1, CREATOR, uint40(nowTs - 121 hours), 3, uint40(nowTs - 200 hours));
        for (uint256 i = 0; i < V.length; ++i) {
            uint256 q = _quota(V[i], 1);
            if (q == 0) continue;
            vm.prank(V[i]);
            voting.commit(1, _h(1, V[i], 1), uint96(q), 0);
        }
        _both("after commit");

        vm.warp(nowTs + DELTA);
        stk.advance(type(uint32).max);
        for (uint256 i = 0; i < V.length; ++i) {
            vm.prank(V[i]);
            voting.reveal(1, 1, SALT);
        }
        _both("after reveal");

        for (uint256 d = 2; d <= 12; ++d) {
            vm.warp(nowTs + d * DELTA);
            stk.advance(type(uint32).max);
            if (d == 8) _inject(3_000e18, 1e18);
            if (d == 10) {
                vm.prank(V[2]);
                stk.claimReward(PayOut(false, false), type(uint32).max);
            }
            _both(string.concat("b", _u(d)));
        }
    }

    function _h(uint256 mid, address v, uint8 opt) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), mid, v, opt, SALT));
    }

    function _quota(address v, uint256 mid) internal returns (uint256 q) {
        (,,, uint40 st) = markets.brief(mid);
        (bool ok, bytes memory ret) = address(stk)
            .call(abi.encodeWithSignature("previewQuota(address,uint256,uint40,uint32)", v, mid, st, uint32(0)));
        assertFalse(ok, "reverts");
        if (ret.length < 36) return 0;
        assembly { q := mload(add(ret, 0x24)) }
    }
}
