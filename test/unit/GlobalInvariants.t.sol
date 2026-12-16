// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";
import {GlobalRaw, AssetRaw, PayOut} from "../../src/interfaces/UnrigTypes.sol";
import {ISovereignVoting} from "../../src/interfaces/ISovereignVoting.sol";

/// Global staking invariants:
/// I2 (`aAt[k]` never changes once written; `injected` / `paidOut` / the cursor only increase),
/// K (after a full advance, `pendingBoundaries() == 0` and `cut.pDone == per(nowTs)`),
/// S′ (`balance + paidOut ≥ injected`, checked with ≥ only).
contract GlobalInvariantsTest is TestBase {
    AdminStub admin;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;

    address constant U = address(0x6100);
    address constant W = address(0x6200);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;

    // I2's "only increases" compares across steps; previous values are kept here
    uint128 prevInj0;
    uint128 prevPaid0;
    uint32 prevNInj0;
    uint32 prevNRec0;
    uint32 prevPDone;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        unrig = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0 = new ERC20Mock("DAI", "DAI", 18);
        a1 = new ERC20Mock("WETH", "WETH", 18);
        stk = new StakingOracleHarness(
            StakingCfg({
                voting: address(0xC0C0),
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
        for (uint256 i = 0; i < 2; ++i) {
            address who = i == 0 ? U : W;
            unrig.transfer(who, 2_000_000e18);
            vm.startPrank(who);
            unrig.approve(address(stk), type(uint256).max);
            stk.stake(500_000e18, 0);
            vm.stopPrank();
        }
        _snap();
    }

    function _snap() internal {
        AssetRaw memory r = stk.assetRaw(0);
        GlobalRaw memory g = stk.globalRaw();
        prevInj0 = r.injected;
        prevPaid0 = r.paidOut;
        prevNInj0 = r.nInj;
        prevNRec0 = r.nRec;
        prevPDone = g.pDone;
    }

    /// I2: the five quantities only increase; S′: the balance covers everything booked
    function _checkI2andS() internal {
        AssetRaw memory r = stk.assetRaw(0);
        GlobalRaw memory g = stk.globalRaw();
        assertGe(uint256(r.injected), uint256(prevInj0), "I2: injected only increases");
        assertGe(uint256(r.paidOut), uint256(prevPaid0), "I2: paidOut only increases");
        assertGe(uint256(r.nInj), uint256(prevNInj0), "I2: inj entries are append-only");
        assertGe(uint256(r.nRec), uint256(prevNRec0), "I2: rec entries are append-only");
        assertGe(uint256(g.pDone), uint256(prevPDone), "I2: the cursor only increases");

        assertGe(
            a0.balanceOf(address(stk)) + uint256(r.paidOut),
            uint256(r.injected),
            unicode"S′: balance + paidOut ≥ injected (≥ only)"
        );
        AssetRaw memory r1 = stk.assetRaw(1);
        assertGe(
            a1.balanceOf(address(stk)) + uint256(r1.paidOut), uint256(r1.injected), unicode"S′: holds for asset 1 too"
        );
        _snap();
    }

    /// K: after a full advance, `pendingBoundaries() == 0` and `pDone == per(nowTs)`
    function _checkK() internal view {
        assertEq(stk.pendingBoundaries(), 0, "K: no pending boundaries after a full advance");
        GlobalRaw memory g = stk.globalRaw();
        uint256 pNow = (block.timestamp - U0) / DELTA;
        assertEq(uint256(g.pDone), pNow, "K: pDone must equal per(nowTs)");
    }

    function _inject(uint256 amount) internal {
        a0.mint(address(stk), amount);
        stk.inject(address(a0));
        a1.mint(address(stk), amount / 3);
        stk.inject(address(a1));
    }

    // ============== Tests ==============

    /// A 20-step timeline: I2 and S′ checked after every step, K after every full advance
    function test_global_invariants_across_a_timeline() public {
        for (uint256 d = 1; d <= 20; ++d) {
            vm.warp(T0 + d * DELTA + 3 hours);
            stk.advance(type(uint32).max);
            _checkK(); // advance(max) must be a full advance
            _checkI2andS();

            if (d % 3 == 0) {
                _inject(1_000e18);
                _checkI2andS();
            }
            if (d % 4 == 0) {
                vm.prank(U);
                stk.stake(1_000e18, type(uint32).max);
                _checkI2andS();
            }
            if (d % 5 == 0) {
                vm.prank(W);
                stk.unstake(1_000e18, type(uint32).max);
                _checkI2andS();
            }
            if (d % 7 == 0) {
                vm.prank(U);
                stk.claimReward(_out(), type(uint32).max);
                _checkI2andS();
            }
        }
    }

    /// `aAt[k]` never changes once written: record the value at every processed boundary, advance a long way,
    /// then re-check each one
    function test_aAt_is_write_once() public {
        vm.warp(T0 + 3 * DELTA);
        stk.advance(type(uint32).max);
        _inject(2_000e18);
        vm.warp(T0 + 6 * DELTA);
        stk.advance(type(uint32).max);

        uint256 p0 = (T0 - U0) / DELTA;
        uint256[2][12] memory seen;
        for (uint256 k = 0; k < 12; ++k) {
            (uint256 v0, uint256 v1) = stk.xAAt(uint32(p0 + k));
            seen[k] = [v0, v1];
        }

        // advance much further, with a few more injections
        for (uint256 d = 7; d <= 20; ++d) {
            vm.warp(T0 + d * DELTA);
            stk.advance(type(uint32).max);
            if (d % 2 == 0) _inject(500e18);
        }

        for (uint256 k = 0; k < 12; ++k) {
            (uint256 v0, uint256 v1) = stk.xAAt(uint32(p0 + k));
            assertEq(v0, seen[k][0], "I2: aAt[k][0] must not change once written");
            assertEq(v1, seen[k][1], "I2: aAt[k][1] must not change once written");
        }
    }

    /// Positive control: with a flagged boundary behind the cursor, `pendingBoundaries()` is nonzero before the
    /// full advance and 0 after it; without this test `_checkK` could pass against a function that always returns 0.
    /// Only a vote escrow flags boundaries (`inject` flags none): it flags `g+1` and `g+1+M` (M = 30 periods), so
    /// after 40 periods and a one-step advance both are still pending.
    function test_positive_control_pendingBoundaries_can_be_nonzero() public {
        vm.warp(T0 + 5 * DELTA);
        stk.advance(type(uint32).max);
        vm.prank(address(0xC0C0));
        stk.setVoteEscrow(U, 1, 1e18, uint40(block.timestamp + 36 hours), uint40(T0 - 200 hours), 0);
        // The voting address is an EOA here; the window-start boost reads `periodAgg`, mocked as (0, 0)
        vm.mockCall(
            address(0xC0C0),
            abi.encodeWithSelector(ISovereignVoting.periodAgg.selector),
            abi.encode(uint96(0), uint96(0))
        );
        vm.warp(block.timestamp + 40 * DELTA);
        stk.advance(1);
        assertTrue(stk.pendingBoundaries() > 0, "flagged boundaries pending after a one-step advance");
        stk.advance(type(uint32).max);
        _checkK();
    }

    function _out() internal pure returns (PayOut memory) {
        return PayOut(false, false);
    }
}
