// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Fixture} from "../base/Fixture.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {PayoutLib} from "../../src/lib/PayoutLib.sol";
import {TokenTransferFailed} from "../../src/interfaces/UnrigErrors.sol";

/// Self-check of the mocks: each mock's key surface is actually reachable, and PayoutLib.send handles all three
/// return behaviors correctly.
contract MocksTest is TestBase, Fixture {
    address constant ALICE = address(0xA11CE);

    function setUp() public {
        deployFixture();
    }

    function test_fixture_wired() public view {
        assertEq(uint256(stable.decimals()), 18, "stable 18");
        assertEq(uint256(usdc.decimals()), 6, "usdc 6");
        assertEq(psm.gem(), address(usdc), "psm gem");
        assertEq(psm.dai(), address(stable), "psm dai");
        assertEq(psm.pocket(), address(pocket), "psm pocket");
        assertEq(psm.to18ConversionFactor(), TO18, "psm to18");
        assertEq(psm.tin(), 0, "tin 0");
        assertEq(psm.tout(), 0, "tout 0");
        assertEq(usdc.allowance(address(pocket), address(psm)), type(uint256).max, "pocket allowance");
        assertEq(oo.getMinimumBond(address(weth)), MIN_BOND, "min bond");
        assertEq(pool.token1(), address(weth), "eth is token1");
    }

    // ───── ERC20Mock ─────

    function test_erc20_decimals_settable() public {
        usdc.setDecimals(2);
        assertEq(uint256(usdc.decimals()), 2, "decimals settable");
    }

    function test_send_ok() public {
        stable.mint(address(this), 100e18);
        PayoutLib.send(address(stable), ALICE, 40e18);
        assertEq(stable.balanceOf(ALICE), 40e18, "send ok");
    }

    /// Returns false → TokenTransferFailed(token)
    function test_send_returns_false() public {
        stable.mint(address(this), 100e18);
        stable.setReturnsFalse(true);
        vm.expectRevert(abi.encodeWithSelector(TokenTransferFailed.selector, address(stable)));
        this.callSend(address(stable), ALICE, 1e18);
    }

    /// Returns nothing (USDT-style) → treated as success
    function test_send_returns_nothing() public {
        stable.mint(address(this), 100e18);
        stable.setReturnsNothing(true);
        PayoutLib.send(address(stable), ALICE, 1e18);
        assertEq(stable.balanceOf(ALICE), 1e18, "no-return token ok");
    }

    /// Token itself reverts → its reason bubbles up unchanged
    function test_send_bubbles_token_reason() public {
        stable.mint(address(this), 100e18);
        stable.setReverting(true);
        vm.expectRevert(bytes("ERC20Mock: forced revert"));
        this.callSend(address(stable), ALICE, 1e18);
    }

    function callSend(address t, address to, uint256 a) external {
        PayoutLib.send(t, to, a);
    }

    // ───── WETH9Mock ─────

    function test_weth_deposit_withdraw() public {
        vm.deal(address(this), 10 ether);
        weth.deposit{value: 3 ether}();
        assertEq(weth.balanceOf(address(this)), 3 ether, "weth in");
        weth.withdraw(1 ether);
        assertEq(weth.balanceOf(address(this)), 2 ether, "weth out");
    }

    receive() external payable {}

    // ───── PsmMock ─────

    function test_psm_sell_buy_1to1() public {
        usdc.mint(address(this), 1_000e6);
        usdc.approve(address(psm), type(uint256).max);
        psm.sellGem(ALICE, 1_000e6);
        assertEq(stable.balanceOf(ALICE), 1_000e18, "sellGem 1:1");
        assertEq(usdc.balanceOf(address(pocket)), 100_000_000e6 + 1_000e6, "usdc to pocket");

        stable.mint(address(this), 500e18);
        stable.approve(address(psm), type(uint256).max);
        psm.buyGem(ALICE, 500e6);
        assertEq(usdc.balanceOf(ALICE), 500e6, "buyGem 1:1");
    }

    function test_psm_halt_and_fee() public {
        psm.setHaltedIn();
        assertEq(psm.tin(), type(uint256).max, "tin halted");
        psm.setTin(1e15);
        assertEq(psm.tin(), 1e15, "tin fee");
        psm.setHaltedOut();
        assertEq(psm.tout(), type(uint256).max, "tout halted");
    }

    // ───── ChainlinkMock ─────

    function test_feed_round() public {
        (uint80 rid, int256 a,, uint256 uAt, uint80 air) = feed.latestRoundData();
        assertEq(uint256(rid), 1, "round id");
        assertEq(a, 3000e8, "answer");
        assertEq(uAt, block.timestamp, "updatedAt");
        assertEq(uint256(air), 1, "answeredInRound");

        feed.setRound(5, -1, 0, 0, 4); // negative answer + incomplete round
        (, int256 a2,,, uint80 air2) = feed.latestRoundData();
        assertTrue(a2 < 0, "negative answer");
        assertTrue(air2 < 5, "incomplete round");
    }

    // ───── UniswapV3PoolMock ─────

    function test_pool_observe_shape() public view {
        uint32[] memory agos = new uint32[](2);
        agos[0] = 1800;
        agos[1] = 0;
        (int56[] memory tc, uint160[] memory spl) = pool.observe(agos);
        assertEq(tc.length, 2, "tc len");
        assertEq(spl.length, 2, "spl len");
        // average tick = (tc[1] − tc[0]) / 1800
        int256 avg = (int256(tc[1]) - int256(tc[0])) / 1800;
        assertEq(avg, int256(AVG_TICK), "avg tick");
    }

    function test_pool_old_reverts() public {
        pool.setReverting(true);
        uint32[] memory agos = new uint32[](2);
        agos[0] = 1800;
        vm.expectRevert(bytes("OLD"));
        pool.observe(agos);
    }

    // ───── UmaOOv3Mock ─────

    function test_oo_assert_and_callbacks() public {
        vm.deal(address(this), 1 ether);
        weth.deposit{value: MIN_BOND}();
        weth.approve(address(oo), MIN_BOND);

        Recipient r = new Recipient();
        bytes32 id = oo.assertTruth(
            bytes("claim text"),
            address(this),
            address(r),
            address(0),
            7200,
            address(weth),
            MIN_BOND,
            bytes32("ASSERT_TRUTH"),
            bytes32(0)
        );
        assertTrue(id != bytes32(0), "id");
        assertEq(weth.balanceOf(address(oo)), MIN_BOND, "bond pulled");
        assertFalse(r.resolvedSeen(), "no callback at assert time");

        oo.dispute(id);
        assertTrue(r.disputedSeen(), "disputed callback");

        oo.resolve(id, true);
        assertTrue(r.resolvedSeen(), "resolved callback");
        assertEq(weth.balanceOf(address(this)), MIN_BOND, "bond returned");
    }
}

contract Recipient {
    bool public resolvedSeen;
    bool public disputedSeen;

    function assertionResolvedCallback(bytes32, bool) external {
        resolvedSeen = true;
    }

    function assertionDisputedCallback(bytes32) external {
        disputedSeen = true;
    }
}
