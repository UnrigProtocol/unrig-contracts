// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Token} from "../../src/Token.sol";
import {
    ERC20InsufficientBalance,
    ERC20InsufficientAllowance,
    ERC20InvalidReceiver,
    ERC20InvalidSpender
} from "../../src/base/Erc20Oz.sol";
import {NotOwner, AlreadyMinter, ZeroAddress} from "../../src/interfaces/UnrigErrors.sol";

/// Token's ERC-20 half, plus duplicate registration.
///
/// ───── Why a separate file ─────
/// `test/unit/Token.t.sol` covers the minting ledger (T1–T11, revoking the last entry, `releaseAndMint`);
/// this file covers `transfer / transferFrom / approve / allowance`.
///
/// This file pins down the following mutations:
///   · `b < value` → `b < value / 2`: inside unchecked, `b - value` wraps to an astronomical number, so a transfer
///     mints money
///   · `cur < value` → `cur < value / 2`: likewise wraps to a near-infinite allowance
///   · `cur != type(uint256).max` → `cur != 0`: a zero allowance is treated as infinite, so anyone can move anyone
///     else's tokens
///   · the allowance decrement line deleted: one approval of 100 can transfer 100 again and again
///   · the duplicate-registration check relaxed: the whole `minterOf` entry is overwritten and `held` resets to zero
///     while `totalHeld` keeps it, so the books never reconcile again
///
/// ───── The numbers are chosen, not arbitrary ─────
/// The two `< value` → `< value / 2` mutations are caught only when `value/2 ≤ balance < value`:
/// balance 60, transfer 100: the original `60 < 100` reverts; in the mutant `60 < 50` is false and lets it through,
/// then `60 - 100` inside `unchecked` wraps to 2^256 − 40. An arbitrary "balance 0, transfer 100" would not catch
/// it (`0 < 50` is still true, so the mutant reverts too).
///
/// ───── One assertion per test ─────
contract TokenErc20Test is TestBase {
    address constant OWNER = address(0x0E7E);
    address constant FUND = address(0xEA71);
    address constant TREASURY = address(0x7A5E);
    address constant GENESIS = address(0x9E11);
    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);
    address constant MALLORY = address(0x2A11);

    /// 2.5B to the Ecosystem Fund (second constructor argument): WP Ch.6, "Total Supply and Issuance";
    /// WP Ch.6, "Ecosystem Fund"
    uint256 constant FUND_SUPPLY = 2_500_000_000e18; // the only pre-mint

    Token tk;

    function setUp() public {
        tk = new Token(OWNER, FUND, TREASURY, GENESIS);
        // Give ALICE a spendable balance: transferred from the Ecosystem Fund address (second constructor argument)
        vm.prank(FUND);
        tk.transfer(ALICE, 100e18);
    }

    // ══════════════ Preconditions (non-degenerate) ══════════════

    function test_premise_alice_has_balance() public view {
        assertEq(tk.balanceOf(ALICE), 100e18, "precondition: ALICE holds 100, or the numbers below mean nothing");
    }

    function test_premise_plain_transfer_works() public {
        vm.prank(ALICE);
        tk.transfer(BOB, 40e18);
        assertEq(
            tk.balanceOf(BOB),
            40e18,
            "precondition: a plain transfer works, otherwise the reverts below might just be everything reverting"
        );
    }

    // ══════════════ Balance check (a transfer that mints money) ══════════════

    /// Balance 60, transfer 100: inside `value/2 = 50 ≤ 60 < 100`.
    /// Relaxing `b < value` to `b < value / 2` makes this test fail.
    function test_transfer_over_balance_reverts_in_the_half_window() public {
        vm.prank(ALICE);
        tk.transfer(BOB, 40e18); // ALICE has 60 left
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(ERC20InsufficientBalance.selector, ALICE, 60e18, 100e18));
        tk.transfer(BOB, 100e18);
    }

    /// The consequence: once relaxed, `unchecked` wraps around, which mints money out of nothing.
    /// This test checks "total supply unchanged" directly, which is closer to the actual harm than checking the revert.
    function test_total_supply_unchanged_after_failed_transfer() public {
        vm.prank(ALICE);
        tk.transfer(BOB, 40e18);
        uint256 before = tk.totalSupply();
        vm.prank(ALICE);
        try tk.transfer(BOB, 100e18) {} catch {}
        assertEq(tk.totalSupply(), before, "failed transfer must not change total supply: the wrap mints money");
    }

    function test_sender_balance_unchanged_after_failed_transfer() public {
        vm.prank(ALICE);
        tk.transfer(BOB, 40e18);
        vm.prank(ALICE);
        try tk.transfer(BOB, 100e18) {} catch {}
        assertEq(tk.balanceOf(ALICE), 60e18, "a failed transfer must not touch the sender's balance");
    }

    /// Edge: transferring exactly the balance must succeed (otherwise the tests above might just be "large amounts
    /// always revert")
    function test_transfer_exactly_the_balance_succeeds() public {
        vm.prank(ALICE);
        tk.transfer(BOB, 100e18);
        assertEq(tk.balanceOf(ALICE), 0, "positive control: transferring out the whole balance is allowed");
    }

    // ══════════════ Insufficient allowance (wraps to a near-infinite allowance) ══════════════

    /// Also inside the half window: allowance 60, transfer 100.
    function test_transferFrom_over_allowance_reverts_in_the_half_window() public {
        vm.prank(ALICE);
        tk.approve(BOB, 60e18);
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(ERC20InsufficientAllowance.selector, BOB, 60e18, 100e18));
        tk.transferFrom(ALICE, BOB, 100e18);
    }

    function test_allowance_unchanged_after_failed_transferFrom() public {
        vm.prank(ALICE);
        tk.approve(BOB, 60e18);
        vm.prank(BOB);
        try tk.transferFrom(ALICE, BOB, 100e18) {} catch {}
        assertEq(tk.allowance(ALICE, BOB), 60e18, "after a failure the allowance must not wrap to a huge number");
    }

    // ══════════════ A zero allowance is not infinite ══════════════

    /// This is the pinning test. Write `cur != type(uint256).max` as `cur != 0` and a spender with a zero allowance
    /// takes the no-decrement branch, i.e. anyone can move anyone else's tokens.
    function test_zero_allowance_is_not_infinite() public {
        vm.prank(MALLORY);
        vm.expectRevert(abi.encodeWithSelector(ERC20InsufficientAllowance.selector, MALLORY, 0, 1e18));
        tk.transferFrom(ALICE, MALLORY, 1e18);
    }

    function test_victim_balance_intact_after_unauthorized_attempt() public {
        vm.prank(MALLORY);
        try tk.transferFrom(ALICE, MALLORY, 1e18) {} catch {}
        assertEq(tk.balanceOf(ALICE), 100e18, "without an approval not a single wei can be taken");
    }

    /// Positive control: an infinite allowance really is not decremented. This shows the branch exists, and that the
    /// test above fails because 0 is treated as infinite, not because the no-decrement branch was deleted.
    function test_infinite_allowance_is_not_consumed() public {
        vm.prank(ALICE);
        tk.approve(BOB, type(uint256).max);
        vm.prank(BOB);
        tk.transferFrom(ALICE, BOB, 30e18);
        assertEq(tk.allowance(ALICE, BOB), type(uint256).max, "infinite allowance is not decremented (as in OZ 5.x)");
    }

    // ══════════════ A finite allowance must be decremented ══════════════

    function test_finite_allowance_is_decremented() public {
        vm.prank(ALICE);
        tk.approve(BOB, 50e18);
        vm.prank(BOB);
        tk.transferFrom(ALICE, BOB, 30e18);
        assertEq(tk.allowance(ALICE, BOB), 20e18, "decremented by exactly the amount used");
    }

    /// The consequence: without the decrement, one approval of 50 can be reused until the owner's balance is drained.
    function test_allowance_cannot_be_reused_beyond_its_amount() public {
        vm.prank(ALICE);
        tk.approve(BOB, 50e18);
        vm.prank(BOB);
        tk.transferFrom(ALICE, BOB, 50e18);
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(ERC20InsufficientAllowance.selector, BOB, 0, 1e18));
        tk.transferFrom(ALICE, BOB, 1e18);
    }

    // ══════════════ Duplicate registration ══════════════

    /// Effective minters are append-only and never revoked. Relaxing this check does not just add a record: the whole
    /// `minterOf` entry is overwritten and `held` resets to zero while the global `totalHeld` keeps it, so the books
    /// never reconcile again.
    function test_registering_the_same_minter_twice_reverts() public {
        vm.prank(OWNER);
        tk.registerMinter(ALICE);
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(AlreadyMinter.selector, uint256(1)));
        tk.registerMinter(ALICE);
    }

    /// The genesis minter (index 0, effective from construction) cannot be registered again either
    function test_genesis_minter_cannot_be_reregistered() public {
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(AlreadyMinter.selector, uint256(0)));
        tk.registerMinter(GENESIS);
    }

    function test_minter_count_unchanged_after_duplicate_attempt() public {
        vm.prank(OWNER);
        tk.registerMinter(ALICE);
        uint256 before = tk.minterCount();
        vm.prank(OWNER);
        try tk.registerMinter(ALICE) {} catch {}
        assertEq(tk.minterCount(), before, "minter count unchanged after the duplicate is rejected");
    }

    // ══════════════ ERC-20 basics ══════════════

    function test_transfer_to_zero_reverts() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(ERC20InvalidReceiver.selector, address(0)));
        tk.transfer(address(0), 1e18);
    }

    function test_approve_zero_spender_reverts() public {
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(ERC20InvalidSpender.selector, address(0)));
        tk.approve(address(0), 1e18);
    }

    function test_fund_supply_total_is_preserved_by_transfers() public {
        vm.prank(ALICE);
        tk.transfer(BOB, 40e18);
        assertEq(
            tk.balanceOf(FUND) + tk.balanceOf(ALICE) + tk.balanceOf(BOB),
            FUND_SUPPLY,
            "transfers only move tokens, never create them: the three balances always sum to the 2.5B"
        );
    }
}
