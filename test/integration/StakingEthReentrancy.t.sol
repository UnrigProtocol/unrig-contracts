// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {Staking} from "../../src/Staking.sol";
import {Token} from "../../src/Token.sol";
import {PayOut} from "../../src/interfaces/UnrigTypes.sol";
import {Reentrant} from "../../src/interfaces/UnrigErrors.sol";

/// Re-entering a Staking write entry point from the native-ETH callback of the dividend payout (`_b7PayReward`)
/// always reverts with `Reentrant`.
///
/// ===== Why this needs its own test =====
///
/// Every other `claimReward` call in the tests uses `PayOut(false, false)`: direct payment. On that path
/// `_b7PayReward` is a single `IERC20.transfer`, and `ERC20Mock` has no callback, so it never reaches
/// the re-entry surface.
///
/// To reach it, the payout has to go through `convertEth`:
///   `claimReward(out{convertEth:true})` → `_payRewardG` → `PayoutLib.pay`
///   → `send(WETH, conv)` → `Converter.payEth` → `WETH.withdraw` → raw call sending native ETH to the recipient
///   → the recipient's `receive()` calls back into `claimReward`
/// This needs a real Converter, real WETH and a malicious recipient, which stubs cannot provide; the `Live`
/// address ring has all of them.
///
/// ===== Why the recipient must swallow the re-entry revert =====
///
/// In `Converter.payEth` the transfer is `ok := call(...)`, and a failure becomes `revert EthRejected(to)`.
/// If the recipient let the inner `Reentrant` bubble up, the outer call would only show `EthRejected`, and
/// there would be no telling whether the lock worked (a broken lock would also get through, just without
/// reverting). So the recipient catches the result with a low-level `call`, records the selector and returns
/// normally, and the test asserts that the selector is exactly `Reentrant`. The assertion is on the custom
/// error, not on "it reverted somehow".
contract EthReentrant {
    Staking internal immutable STK;

    bool public armed;
    uint256 public hits; // times receive was hit
    bool public innerOk; // whether the re-entrant call succeeded (true if the lock is broken)
    bytes4 public innerSel; // revert selector of the re-entrant call
    uint256 public received; // native ETH received

    constructor(Staking s) {
        STK = s;
    }

    function stakeAll(Token t, uint96 amount) external {
        t.approve(address(STK), type(uint256).max);
        STK.stake(amount, 0);
    }

    function claim(PayOut calldata out, uint32 maxClassify) external {
        armed = true;
        STK.claimReward(out, maxClassify);
        armed = false;
    }

    /// Same native-ETH path without re-entry: shows that the failure above comes from the lock, not from the path
    /// itself being broken
    function claimQuiet(PayOut calldata out, uint32 maxClassify) external {
        STK.claimReward(out, maxClassify);
    }

    receive() external payable {
        received += msg.value;
        if (!armed) return;
        armed = false; // re-enter only once, so a broken lock does not recurse forever
        hits += 1;
        (bool ok, bytes memory ret) = address(STK)
            .call(abi.encodeWithSignature("claimReward((bool,bool),uint32)", PayOut(false, false), uint32(0)));
        innerOk = ok;
        if (!ok && ret.length >= 4) {
            innerSel = bytes4(ret);
        }
        // Do not bubble up: payEth would turn it into EthRejected and hide the Reentrant
    }
}

contract StakingEthReentrancyTest is TestBase, Live {
    uint256 constant T0 = 1_700_000_000;
    uint96 constant STAKE = 2_000_000e18;
    uint256 constant REWARD = 10 ether;

    EthReentrant bob;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();

        bob = new EthReentrant(staking);

        // Stake early (WP Ch.5, "Voting Eligibility and Allowance": the allowance at commit uses the stake from
        // 3 days earlier)
        vm.prank(address(ecoFund)); // test funds: the only premint at deploy is the ecosystem fund's
        unrig.transfer(address(bob), uint256(STAKE));
        bob.stakeAll(unrig, STAKE);

        // Send a WETH dividend to the staking contract and credit it. The deposit also backs WETH9Mock with
        // real ETH, so the Converter's later withdraw has something to pay out.
        vm.deal(address(this), 1_000 ether);
        weth.deposit{value: REWARD}();
        weth.transfer(address(staking), REWARD);
        assertEq(staking.inject(address(weth)), REWARD, "WETH dividend credited");

        // Run through the release curve (M = 30 periods, DELTA = 1 day) so the asset1 leg has something to claim
        vm.warp(T0 + 40 days);
        for (uint256 i = 0; i < 64; ++i) {
            if (staking.advance(type(uint32).max) == 0) break;
        }
    }

    /// Pinning test: re-entering `claimReward` from the native-ETH callback must hit the transient lock.
    ///
    /// With a broken lock (`tstore(LOCK_SLOT, 0)`), `innerOk` becomes true and `innerSel` becomes 0, so both
    /// assertions fail.
    function test_reentry_from_native_eth_callback_is_Reentrant() public {
        bob.claim(outNativeEth(), type(uint32).max);

        // Positive precondition: the callback was really hit and native ETH really arrived. Otherwise the two
        // assertions below are vacuous (never reaching the re-entry surface trivially means "no successful re-entry").
        assertEq(bob.hits(), 1, "recipient's receive was hit once (the native-ETH path was really taken)");
        assertTrue(bob.received() > 0, "native ETH actually arrived");

        assertTrue(!bob.innerOk(), "the re-entrant call did not succeed");
        assertEq(bob.innerSel(), Reentrant.selector, "and its revert reason is exactly Reentrant");
    }

    /// Control: without re-entry the same native-ETH path works (so the failure in the test above is not the path
    /// itself being broken)
    function test_native_eth_payout_works_without_reentry() public {
        uint256 e0 = address(bob).balance;
        bob.claimQuiet(outNativeEth(), type(uint32).max);
        assertTrue(address(bob).balance > e0, "native ETH paid out normally");
        assertEq(bob.hits(), 0, "no re-entry in this test");
    }
}
