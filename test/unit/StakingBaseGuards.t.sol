// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, MarketsStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {Staking} from "../../src/Staking.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {PayOut} from "../../src/interfaces/UnrigTypes.sol";
import {ZeroAddress, RolesNotDistinct, DecimalsNot18} from "../../src/interfaces/UnrigErrors.sol";

/// `StakingBase` constructor guards and derived constants.
///
/// This file pins two things:
///   · `T30 = m * delta` → `m + delta`: the release period collapses from 30 days to about 1 day, injected
///     dividends are released almost at once, and whoever is staked at that moment takes all of it; the 30-day
///     linear release no longer holds.
///   · the constructor not checking `voting`: `VOTING` could be deployed as 0; at classification `ballotOf` /
///     `verdictOf` would call an empty address, the staticcall returns empty data → decoding reverts → every
///     account holding ballots is stuck for good.
///
/// ----- The release-period threshold is computed -----
/// `T30` is `internal immutable` with no getter, so it can only be observed through behavior.
/// This config has `delta = 1 day, m = 30` → the correct `T30 = 30 days`; the mutant gives
/// `30 + 86400 ≈ 1.0003 days`. So 3 days after an inject the correct version has released only about 10%, while the
/// mutant has long since released everything (about 10x apart). 3 days rather than 15 keeps the two far enough
/// apart that the rounding details of the release formula do not matter.
contract StakingBaseGuardsTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    Staking stk;

    address constant TREASURY = address(0x7A5E);
    address constant GENESIS = address(0x9E11);
    address constant ALICE = address(0xA11CE);
    address constant VOTING_ADDR = address(0xC0427);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;

    uint96 constant STAKE = 1_000_000e18;
    uint256 constant DIV = 3_000e18;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 60 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        markets = new MarketsStub();
        unrig = new Token(address(this), address(this), TREASURY, GENESIS);
        a0 = new ERC20Mock("Dai Stablecoin (mock)", "DAI", 18);
        a1 = new ERC20Mock("Wrapped Ether (mock)", "WETH", 18);
        stk = new Staking(_cfg(VOTING_ADDR));

        unrig.transfer(ALICE, uint256(STAKE) * 2);
        vm.startPrank(ALICE);
        unrig.approve(address(stk), type(uint256).max);
        stk.stake(STAKE, 0);
        vm.stopPrank();
    }

    function _cfg(address voting_) internal view returns (StakingCfg memory) {
        return StakingCfg({
            voting: voting_,
            token: address(unrig),
            asset0: address(a0),
            asset1: address(a1),
            converter: address(0xC0f7),
            ledger: address(0),
            staking: address(0),
            u0: U0,
            minterIndex: 0
        });
    }

    function _inject(uint256 amount) internal {
        a0.mint(address(stk), amount);
        stk.inject(address(a0));
    }

    /// Claims once and returns how much a0 was actually received
    function _claim(address who) internal returns (uint256) {
        uint256 before = a0.balanceOf(who);
        stk.advance(type(uint32).max);
        vm.prank(who);
        stk.claimReward(PayOut({convertStable: false, convertEth: false}), type(uint32).max);
        return a0.balanceOf(who) - before;
    }

    // ============== 30-day linear release ==============

    /// Precondition: the only staker should eventually be able to claim something after an inject (otherwise the
    /// two tests below might only be showing "never claimable")
    function test_premise_something_is_released_eventually() public {
        _inject(DIV);
        vm.warp(block.timestamp + 40 days);
        assertGe(_claim(ALICE), DIV - DIV / 100, "precondition: after 30 days everything due has been released");
    }

    /// Pinning test: with `T30 = m * delta` changed to `m + delta`, the release period collapses from 30 days to
    /// about 1 day and everything is out well before day 3, so this test fails.
    /// If the 30-day linear release breaks, whoever is staked at the moment of the inject takes it all at once and
    /// later stakers get nothing, whereas the release is meant to be spread over 30 days.
    function test_only_a_tenth_is_out_after_three_days() public {
        _inject(DIV);
        vm.warp(block.timestamp + 3 days);
        uint256 got = _claim(ALICE);
        assertLe(got, DIV / 4, "3 days should release only about 1/10; at 1 day this would be the full amount");
    }

    /// The other side: something really was released, not "nothing at all".
    /// Only the two tests together bound the range: with "≤ 1/4" alone, "always release 0" would also pass.
    function test_something_is_out_after_three_days() public {
        _inject(DIV);
        vm.warp(block.timestamp + 3 days);
        assertTrue(_claim(ALICE) > 0, "3 days should release a part, not zero");
    }

    /// Monotonicity: 3 more days later there is more to claim; collapsed to 1 day, the second claim would be 0.
    function test_more_comes_out_as_time_passes() public {
        _inject(DIV);
        vm.warp(block.timestamp + 3 days);
        _claim(ALICE);
        vm.warp(block.timestamp + 3 days);
        assertTrue(_claim(ALICE) > 0, "the release is spread over 30 days, so the second 3 days should release more");
    }

    // ============== The constructor must check VOTING ==============

    /// Pinning test: deleting `|| c.voting == address(0)` makes this test fail.
    /// The consequence is not a failed deployment but a successful deployment of a half-broken protocol: at
    /// classification `ballotOf` / `verdictOf` call an empty address, the staticcall returns empty data and
    /// decoding reverts → no account holding ballots can ever be classified, and principal and dividends are
    /// stuck together.
    ///
    /// Note: a constructor revert can only be caught across an external call (see the note at the top of
    /// `Converter.t.sol`), hence the detour through `StakingDeployer`.
    function test_zero_voting_cannot_deploy() public {
        StakingDeployer d = new StakingDeployer();
        vm.expectRevert(ZeroAddress.selector);
        d.deploy(_cfg(address(0)));
    }

    /// Positive control: with both nonzero, deployment succeeds
    function test_both_nonzero_deploys_fine() public {
        StakingDeployer d = new StakingDeployer();
        Staking s = d.deploy(_cfg(VOTING_ADDR));
        assertEq(
            s.VOTING(), VOTING_ADDR, "positive control: a normal config deploys, and VOTING is the address passed in"
        );
    }

    // ========== Symmetric pairs: test both sides ==========
    //
    // These two mutations follow the same pattern: testing only the first of a symmetric pair does not catch them.
    //   · deleting the whole `|| c.asset1 == c.token` term
    //   · changing "check asset1's decimals" to "check asset0's decimals twice"
    // → When testing guards, give each symmetric term its own test. Test only the first and the second has zero
    //   coverage.

    /// Pinning test: a dividend asset must not be the staking token. Otherwise `inject` would book the principal
    /// users staked as dividend and distribute it to everyone: stakers' principal would simply be handed out.
    function test_asset1_cannot_be_the_staking_token() public {
        StakingCfg memory c = _cfg(VOTING_ADDR);
        c.asset1 = address(unrig);
        StakingDeployer d = new StakingDeployer();
        vm.expectRevert(RolesNotDistinct.selector);
        d.deploy(c);
    }

    /// The other side of the pair (pinned too, so it cannot be deleted later the other way round)
    function test_asset0_cannot_be_the_staking_token() public {
        StakingCfg memory c = _cfg(VOTING_ADDR);
        c.asset0 = address(unrig);
        StakingDeployer d = new StakingDeployer();
        vm.expectRevert(RolesNotDistinct.selector);
        d.deploy(c);
    }

    /// Third term: the two dividend assets must not be the same either
    function test_the_two_assets_must_differ() public {
        StakingCfg memory c = _cfg(VOTING_ADDR);
        c.asset1 = c.asset0;
        StakingDeployer d = new StakingDeployer();
        vm.expectRevert(RolesNotDistinct.selector);
        d.deploy(c);
    }

    /// Pinning test: `asset1`'s decimals must actually be checked.
    /// With a 6-decimal stablecoin plugged in, the same ×P accumulator distributes on an 18-decimal basis and
    /// dividends are off by 12 orders of magnitude.
    function test_asset1_decimals_are_checked() public {
        ERC20Mock six = new ERC20Mock("USD Coin (mock)", "USDC", 6);
        StakingCfg memory c = _cfg(VOTING_ADDR);
        c.asset1 = address(six);
        StakingDeployer d = new StakingDeployer();
        vm.expectRevert(abi.encodeWithSelector(DecimalsNot18.selector, address(six)));
        d.deploy(c);
    }

    /// The other side of the pair
    function test_asset0_decimals_are_checked() public {
        ERC20Mock six = new ERC20Mock("USD Coin (mock)", "USDC", 6);
        StakingCfg memory c = _cfg(VOTING_ADDR);
        c.asset0 = address(six);
        StakingDeployer d = new StakingDeployer();
        vm.expectRevert(abi.encodeWithSelector(DecimalsNot18.selector, address(six)));
        d.deploy(c);
    }
}

/// A constructor revert can only be caught across an external call (`vm.expectRevert` applies only to the next
/// CALL; a direct `new` lets the revert bubble up into the test's own frame, Foundry then reports a pass, and the
/// test checks nothing).
contract StakingDeployer {
    function deploy(StakingCfg memory c) external returns (Staking) {
        return new Staking(c);
    }
}
