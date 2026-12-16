// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Token} from "../../src/Token.sol";
import {RolesNotDistinct} from "../../src/interfaces/UnrigErrors.sol";

/// The two addresses wired in at construction must be two different addresses.
///
/// WP Ch.6, "Total Supply and Issuance"; WP Ch.6, "Ecosystem Fund": total supply 50B = 42.5B market minting
/// + 5B Early Rewards + 2.5B Ecosystem Fund. At deployment only the Ecosystem Fund's 2.5B is minted; there is no
/// other premine.
///
/// The `Token.sol` constructor mints 2.5B to `ecosystemFund_` and makes `earlyRewards_` the only address that can
/// call `mintEarlyRewards`. Both are immutable and Token is deployed only once: if the same address were passed for
/// both, the fund contract would also hold the minting right for the 5B of Early Rewards, irreversibly. So the
/// constructor rejects it.
///
/// This is the same rule as `treasury_ == team_ → RolesNotDistinct()` in `Admin.sol`: different roles never share
/// an address. The error reuses `RolesNotDistinct`; no new declaration.
///
/// ───── One assertion per test ─────
/// A defective version reverts at the first assertion, so any later assertions packed into the same test would never
/// run.
contract TokenCtorRolesTest is TestBase {
    address constant OWNER = address(0x0E7E);
    address constant FUND = address(0xEC0F);
    address constant EARLY_REWARDS = address(0xEA71);
    address constant GENESIS = address(0x9E11);

    /// The figure from WP Ch.6, "Total Supply and Issuance" / "Ecosystem Fund", hard-coded here rather than read from
    /// Token (the expected value comes from the whitepaper, not the implementation)
    uint256 constant FUND_SUPPLY = 2_500_000_000e18;

    // ══════════════ The guard itself ══════════════

    /// Pinning test: two identical addresses must fail to deploy.
    /// Delete `if (ecosystemFund_ == earlyRewards_) revert RolesNotDistinct();` from `Token.sol` and this test fails.
    function test_same_address_for_fund_and_early_rewards_is_rejected() public {
        vm.expectRevert(RolesNotDistinct.selector);
        new Token(OWNER, FUND, FUND, GENESIS);
    }

    /// Positive control: two different addresses must deploy.
    /// Without this test, the one above could be fooled by a constructor that always reverts.
    function test_two_distinct_addresses_deploy_fine() public {
        Token t = new Token(OWNER, FUND, EARLY_REWARDS, GENESIS);
        assertTrue(address(t) != address(0), "precondition: deploys fine with two different addresses");
    }

    // ══════════════ 2.5B goes to the Ecosystem Fund, not a single token anywhere else ══════════════

    /// WP Ch.6, "Ecosystem Fund": 2.5B goes to the Ecosystem Fund account at deployment.
    function test_fund_receives_two_and_a_half_billion() public {
        Token t = new Token(OWNER, FUND, EARLY_REWARDS, GENESIS);
        assertEq(t.balanceOf(FUND), FUND_SUPPLY, "2.5B tokens go to the Ecosystem Fund");
    }

    /// Early Rewards are recorded first and minted only on unlock: the EarlyRewards address holds nothing at
    /// deployment (WP Ch.6, "Total Supply and Issuance").
    function test_early_rewards_address_receives_nothing() public {
        Token t = new Token(OWNER, FUND, EARLY_REWARDS, GENESIS);
        assertEq(t.balanceOf(EARLY_REWARDS), 0, "Early Rewards are not pre-minted");
    }

    /// Total supply after deployment is exactly 2.5B, not a wei more or less (WP Ch.6, "Total Supply and Issuance").
    /// This is independent of the two tests above: both could pass while a third mint happened somewhere else.
    function test_total_supply_at_deploy_is_exactly_two_point_five_billion() public {
        Token t = new Token(OWNER, FUND, EARLY_REWARDS, GENESIS);
        assertEq(t.totalSupply(), FUND_SUPPLY, "only the Ecosystem Fund's 2.5B is minted, no other premine");
    }

    // ══════════════ The addresses cannot change afterwards ══════════════

    /// `ecosystemFund` and `earlyRewards` are immutable: after construction they read back as the two values passed in.
    /// This test guards the premise itself ("a wrong value is irreversible"): because it cannot be changed, the
    /// constructor must reject it.
    function test_ctor_addresses_are_what_was_passed_in() public {
        Token t = new Token(OWNER, FUND, EARLY_REWARDS, GENESIS);
        assertEq(t.ecosystemFund(), FUND, "ecosystemFund is the constructor argument; there is no other source");
    }

    function test_early_rewards_address_is_what_was_passed_in() public {
        Token t = new Token(OWNER, FUND, EARLY_REWARDS, GENESIS);
        assertEq(t.earlyRewards(), EARLY_REWARDS, "earlyRewards is the constructor argument; there is no other source");
    }
}
