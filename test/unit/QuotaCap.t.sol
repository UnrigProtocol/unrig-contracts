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

/// The cap on the voting allowance from the next-version minter's effective time, and the `capSet` / `capEff`
/// cache.
///
/// Rule (`_quota`):
///   `hist = _balBefore(voter, nowTs − 72h)`;
///   if the next minter registration has taken effect (`minterAt(MINTER_INDEX_ + 1)` is non-empty and its
///   `effectiveAt` has been reached), also take `t = max(effectiveAt, market startTime)` and
///   `hist = min(hist, _balBefore(voter, t))`.
///   Cache: `capSet` is set only once the registration is effective, and after that `capEff` never changes;
///   until then it is re-read every time.
contract QuotaCapTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address constant V = address(0xB201);
    address constant NEXT_MINTER = address(0x11E4);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;
    uint256 constant MID = 1;
    uint40 END;
    bytes32 constant SALT = keccak256("q");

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

        unrig.transfer(V, 3_000_000e18);
        vm.prank(V);
        unrig.approve(address(stk), type(uint256).max);
    }

    function _addrOf(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    /// First field of the previewQuota revert data: q
    function _quota(uint256 mid) internal returns (uint256 q) {
        (,,, uint40 startTime) = markets.brief(mid);
        (bool s, bytes memory ret) = address(stk)
            .call(abi.encodeWithSignature("previewQuota(address,uint256,uint40,uint32)", V, mid, startTime, uint32(0)));
        assertFalse(s, "preview reverts");
        if (ret.length < 36) return 0;
        assembly { q := mload(add(ret, 0x24)) }
    }

    function _openMarket(uint256 mid, uint40 startTime) internal {
        END = uint40(block.timestamp - 121 hours);
        markets.setBrief(mid, CREATOR, END, 3, startTime);
    }

    // ══════════════ Cap ══════════════

    /// No next registration: the allowance is limited only by the 3-day lookback and the stake; no cap
    function test_no_next_minter_no_cap() public {
        vm.prank(V);
        stk.stake(1_000_000e18, 0);
        vm.warp(T0 + 80 hours);
        _openMarket(MID, uint40(T0));
        uint256 q = _quota(MID);
        assertTrue(q > 0, "nonzero allowance with no next registration");
        // allowance ≈ (hist − used) / 10
        assertApproxRel(q, 100_000e18, 10_000, "about a tenth of the balance 3 days earlier");
    }

    /// Stake added after `nextEff` does not count: whatever is staked after the next registration takes effect
    /// stays out of the allowance base
    function test_stake_after_nextEff_is_not_counted() public {
        vm.prank(V);
        stk.stake(1_000_000e18, 0); // stake 1M at T0

        // Register the next minter; it takes effect after 168 hours
        unrig.registerMinter(NEXT_MINTER);
        (, uint40 eff) = _minterAt(1);
        assertTrue(eff > T0, "the next registration has an effective time");

        // Add 2M after it takes effect
        vm.warp(uint256(eff) + 1 hours);
        vm.prank(V);
        stk.stake(2_000_000e18, type(uint32).max);

        vm.warp(uint256(eff) + 80 hours);
        _openMarket(MID, uint40(T0)); // startTime is before nextEff, so the cap point is nextEff
        uint256 q = _quota(MID);

        // Capped at the balance at nextEff (1M), not the current 3M
        assertApproxRel(q, 100_000e18, 10_000, "stake added after nextEff is not in the allowance base");
        assertTrue(q < 150_000e18, "must never compute a 300k allowance from 3M");
    }

    /// A market whose `startTime` is after `nextEff` is capped at `startTime` (the later of the two points)
    function test_startTime_later_than_nextEff_uses_startTime() public {
        vm.prank(V);
        stk.stake(1_000_000e18, 0);
        unrig.registerMinter(NEXT_MINTER);
        (, uint40 eff) = _minterAt(1);

        // Add stake after it takes effect
        vm.warp(uint256(eff) + 1 hours);
        vm.prank(V);
        stk.stake(2_000_000e18, type(uint32).max);

        // The market's startTime is later (after the added stake) → the cap point is startTime, the base is 3M
        uint40 startTime = uint40(block.timestamp + 1 hours);
        vm.warp(uint256(startTime) + 80 hours);
        _openMarket(2, startTime);
        uint256 q = _quota(2);
        assertApproxRel(q, 300_000e18, 10_000, "startTime after nextEff: capped at startTime");
    }

    /// An implementation that takes the earlier point must fail: `t = max(effAt, floorAt)`; taking the earlier
    /// point understates the allowance
    function test_takes_the_later_of_the_two_points() public {
        vm.prank(V);
        stk.stake(1_000_000e18, 0);
        unrig.registerMinter(NEXT_MINTER);
        (, uint40 eff) = _minterAt(1);
        vm.warp(uint256(eff) + 1 hours);
        vm.prank(V);
        stk.stake(2_000_000e18, type(uint32).max);

        uint40 startTime = uint40(block.timestamp + 1 hours);
        vm.warp(uint256(startTime) + 80 hours);
        _openMarket(2, startTime);
        uint256 qLater = _quota(2);

        // If the implementation took the earlier point (nextEff), the base would be 1M and the allowance about 100k
        assertTrue(
            qLater > 150_000e18,
            "must take the later point (startTime); the earlier one gives about 100k and fails this test"
        );
    }

    // ══════════════ Cache ══════════════

    /// Once `capSet` is set, `capEff` never changes; registering another entry does not affect the cached value.
    ///
    /// If V had staked only once at T0, `_balBefore(V, eff)` and `_balBefore(V, nowTs − 72h)` would be the same
    /// number, the cap step would make no difference, and `q1 == q2` would compare two numbers that were never
    /// capped. So V adds twice as much stake after the effective time, so that the cap actually lowers the
    /// allowance: the base stays at the 1M held at the effective time.
    ///
    /// The third registration is what catches the defect: if `minterAt(MINTER_INDEX_ + 1)` reads a different
    /// index, that entry is not yet effective ⇒ no cap at all ⇒ the allowance jumps back to 300k.
    function test_cap_is_frozen_once_set() public {
        vm.prank(V);
        stk.stake(1_000_000e18, 0);
        unrig.registerMinter(NEXT_MINTER);
        (, uint40 eff) = _minterAt(1);

        // Add twice the stake after the effective time: it stays out of the allowance base, so the cap matters
        vm.warp(uint256(eff) + 1 hours);
        vm.prank(V);
        stk.stake(2_000_000e18, type(uint32).max);

        vm.warp(uint256(eff) + 80 hours);
        _openMarket(MID, uint40(T0));
        uint256 q1 = _quota(MID); // this call caches the cap
        assertApproxRel(q1, 100_000e18, 10_000, "precondition: the cap is in effect (uncapped would be 300k)");
        assertTrue(
            q1 < 150_000e18,
            "precondition: not computed from the current 3M, or the comparison below is between two uncapped numbers"
        );

        // Register one more (index 2): it is not yet effective itself and has no effect on entry MINTER_INDEX_ + 1 = 1
        unrig.registerMinter(address(0x2222));
        (, uint40 eff2) = _minterAt(2);
        assertTrue(
            uint256(eff2) > block.timestamp,
            "precondition: the third entry is not yet effective (reading the wrong index then gives no cap at all)"
        );
        uint256 q2 = _quota(MID);
        assertEq(q1, q2, "registering another entry must not change the cached cap");
    }

    function _minterAt(uint256 i) internal view returns (address m, uint40 eff) {
        (bool ok, bytes memory ret) = address(unrig).staticcall(abi.encodeWithSignature("minterAt(uint256)", i));
        if (!ok || ret.length < 64) return (address(0), 0);
        (m, eff) = abi.decode(ret, (address, uint40));
    }
}
