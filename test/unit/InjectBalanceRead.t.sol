// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";

/// Asset whose `balanceOf` writes state: proves that `inject` reads the balance with STATICCALL
contract WritingBalanceAsset {
    uint8 public decimals = 18;
    uint256 public touched;
    mapping(address => uint256) internal _bal;

    function mint(address to, uint256 a) external {
        _bal[to] += a;
    }

    function balanceOf(address who) external returns (uint256) {
        touched += 1; // in a static context this write makes the whole call fail
        return _bal[who];
    }

    function transfer(address, uint256) external pure returns (bool) {
        return true;
    }

    function transferFrom(address, address, uint256) external pure returns (bool) {
        return true;
    }

    function approve(address, uint256) external pure returns (bool) {
        return true;
    }
}

/// Asset whose `balanceOf` tries to call back into `inject`. It does not write its own state, so it runs in a
/// static context; but the `inject` it sends changes state, so that call always fails there and the asset can
/// only swallow the failure
contract CallbackBalanceAsset {
    uint8 public decimals = 18;
    address public target;
    mapping(address => uint256) internal _bal;

    function mint(address to, uint256 a) external {
        _bal[to] += a;
    }

    function arm(address t) external {
        target = t;
    }

    function balanceOf(address who) external view returns (uint256) {
        if (target != address(0)) {
            (bool ok,) = target.staticcall(abi.encodeWithSignature("inject(address)", address(this)));
            ok; // always fails (no state changes in a static context); swallowed
        }
        return _bal[who];
    }

    function transfer(address, uint256) external pure returns (bool) {
        return true;
    }

    function transferFrom(address, address, uint256) external pure returns (bool) {
        return true;
    }

    function approve(address, uint256) external pure returns (bool) {
        return true;
    }
}

/// The `inject` half: re-entering `inject` → credits 0.
/// (The other half, re-entering `claimReward` during a native-ETH dividend payout → `Reentrant`, needs a real
/// Converter and is not set up here.)
///
/// `inject` must not revert for any storage state and must run in constant steps, so it has no transient lock.
/// What stops the same funds from being credited twice is the saturating difference `x = balance − held`,
/// not a lock.
contract InjectBalanceReadTest is TestBase {
    AdminStub admin;
    Token unrig;
    CallbackBalanceAsset evil;
    ERC20Mock a1;
    StakingOracleHarness stk;

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        unrig = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        evil = new CallbackBalanceAsset();
        a1 = new ERC20Mock("WETH", "WETH", 18);
        stk = new StakingOracleHarness(
            StakingCfg({
                voting: address(0xC0C0),
                token: address(unrig),
                asset0: address(evil),
                asset1: address(a1),
                converter: address(0xC0f7),
                ledger: address(0),
                staking: address(0),
                u0: U0,
                minterIndex: 0
            })
        );
        unrig.approve(address(stk), type(uint256).max);
        stk.stake(1_000_000e18, 0);
    }

    /// `inject` reads the balance with STATICCALL (`StakingGlobal.inject` calls `balanceOf` through the local
    /// interface `IERC20` in StakingGlobal.sol, where it is declared `view`), so re-entering `inject` from
    /// `balanceOf` cannot even be attempted: a static context allows no state-changing call.
    ///
    /// This test proves it with an asset whose `balanceOf` writes its own state: under a plain CALL the write
    /// would succeed and `inject` would return normally; under STATICCALL the whole call reverts.
    function test_balanceOf_is_read_by_staticcall() public {
        WritingBalanceAsset w = new WritingBalanceAsset();
        StakingOracleHarness s2 = new StakingOracleHarness(
            StakingCfg({
                voting: address(0xC0C0),
                token: address(unrig),
                asset0: address(w),
                asset1: address(a1),
                converter: address(0xC0f7),
                ledger: address(0),
                staking: address(0),
                u0: U0,
                minterIndex: 0
            })
        );
        w.mint(address(s2), 1_000e18);
        (bool ok,) = address(s2).call(abi.encodeWithSignature("inject(address)", address(w)));
        assertFalse(
            ok, unicode"balanceOf writes state → fails in a static context → the balance is read with STATICCALL"
        );
        assertEq(w.touched(), 0, "the write did not happen (the static call reverted as a whole)");
    }

    /// The asset tries to call back into `inject` from `balanceOf`: the callback always fails and is swallowed,
    /// and the outer `inject` proceeds normally and credits exactly once
    function test_reentry_from_balanceOf_is_impossible() public {
        evil.mint(address(stk), 1_000e18);
        evil.arm(address(stk));
        uint256 c = stk.inject(address(evil));
        assertEq(c, 1_000e18, "outer call credits the full amount as usual");

        (uint256 injected,) = _flow0();
        assertEq(injected, 1_000e18, "the same funds are credited only once");

        // One more transfer; the books still balance
        evil.mint(address(stk), 500e18);
        assertEq(stk.inject(address(evil)), 500e18, "the second transfer is credited as usual");
        (injected,) = _flow0();
        assertEq(injected, 1_500e18, "cumulative total == amount actually sent");
    }

    /// Positive control: unarmed, the asset behaves normally, so the result above is not caused by a broken asset
    function test_plain_inject_is_normal() public {
        evil.mint(address(stk), 700e18);
        uint256 c = stk.inject(address(evil));
        assertEq(c, 700e18, "a plain inject credits the full amount");
    }

    function _flow0() internal view returns (uint256 injected, uint256 paidOut) {
        (bool ok, bytes memory ret) = address(stk).staticcall(abi.encodeWithSignature("assetRaw(uint256)", uint256(0)));
        assertTrue(ok, "assetRaw");
        assembly {
            injected := mload(add(ret, 0x80))
            paidOut := mload(add(ret, 0xa0))
        }
    }
}
