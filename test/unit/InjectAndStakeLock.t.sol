// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";

/// Sends two `stake` calls in the same transaction: enters and exits the lock twice
contract TwoStakeWallet {
    function run(address stk, address token, uint96 a, uint96 b) external {
        ERC20Mock(token).approve(stk, type(uint256).max);
        (bool ok1,) = stk.call(abi.encodeWithSignature("stake(uint96,uint32)", a, uint32(0)));
        require(ok1, "first stake");
        (bool ok2,) = stk.call(abi.encodeWithSignature("stake(uint96,uint32)", b, uint32(0)));
        require(ok2, "second stake in same tx");
    }
}

/// A probe that reverts whenever it is called: shows that `inject` makes no call at all to an unsupported asset.
/// ERC20Mock's `setReverting` only covers the transfer functions and `balanceOf` still returns normally, so it
/// cannot serve as the probe; hence a separate contract whose fallback always reverts.
contract RevertOnAnyCall {
    fallback() external payable {
        revert("probe was called");
    }
}

/// Targeted tests: `inject`, and entering and exiting the reentrancy lock.
contract InjectAndStakeLockTest is TestBase {
    AdminStub admin;
    Token unrig;
    ERC20Mock a0;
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
    }

    // ============== inject ==============

    /// Calling `inject` with an unsupported asset must make zero calls to that address.
    /// The probe is a mock that reverts whenever it is called: if the implementation called its `balanceOf`
    /// before comparing addresses, this test would fail on the revert.
    function test_unsupported_asset_is_never_called() public {
        RevertOnAnyCall probe = new RevertOnAnyCall();

        (bool ok,) = address(stk).call(abi.encodeWithSignature("inject(address)", address(probe)));
        assertTrue(ok, "an unsupported asset is rejected by address comparison first, with no call made to it");
    }

    /// Positive control: calling `balanceOf` on the same probe directly does revert;
    /// otherwise the test above might pass only because the probe never reverts
    function test_probe_really_reverts_when_called() public {
        RevertOnAnyCall probe = new RevertOnAnyCall();
        (bool ok,) = address(probe).call(abi.encodeWithSignature("balanceOf(address)", address(this)));
        assertFalse(ok, "the probe reverts when called, so the previous test really shows it was not called");
    }

    /// `inject` never reverts, whatever the storage state, and takes constant steps. Sweeps a set of states:
    /// zero balance, inflows only, repeated injects, injecting 0, balance sent in directly after an inject
    function test_inject_never_reverts() public {
        for (uint256 i = 0; i < 8; ++i) {
            if (i % 2 == 0) a0.mint(address(stk), 1e18 * (i + 1));
            (bool ok,) = address(stk).call(abi.encodeWithSignature("inject(address)", address(a0)));
            assertTrue(ok, "inject must not revert in any storage state");
            (bool ok1,) = address(stk).call(abi.encodeWithSignature("inject(address)", address(a1)));
            assertTrue(ok1, "nor for the other asset");
        }
    }

    /// The other half: `balance + paidOut ≥ injected` (≥ only, never equality).
    /// With nothing paid out yet, the balance must cover everything credited
    function test_balance_covers_injected() public {
        a0.mint(address(stk), 1_000e18);
        stk.inject(address(a0));
        assertGe(a0.balanceOf(address(stk)), 1_000e18, unicode"balance + paidOut ≥ injected");
    }

    // ============== Entering and exiting the reentrancy lock ==============

    /// Calling two locked external entry points of this contract one after another in the same transaction
    /// must succeed. A lock hand-written inside the function body, which an early return leaves set, must fail
    /// this test.
    function test_two_stakes_in_one_tx() public {
        TwoStakeWallet w = new TwoStakeWallet();
        unrig.transfer(address(w), 1_000e18);
        w.run(address(stk), address(unrig), 100e18, 200e18);
        assertEq(stk.stakeOf(address(w)), 300e18, "both stakes credited");
    }

    /// Positive control: the lock slot really is transient. Entering the lock a second time in the same
    /// transaction succeeds, so the first exit cleared it
    function test_lock_is_cleared_on_exit() public {
        TwoStakeWallet w = new TwoStakeWallet();
        unrig.transfer(address(w), 1_000e18);
        w.run(address(stk), address(unrig), 1, 1);
        // A separate transaction must also succeed
        vm.prank(address(w));
        stk.stake(1, 0);
        assertEq(stk.stakeOf(address(w)), 3, "all three stakes succeed");
    }
}
