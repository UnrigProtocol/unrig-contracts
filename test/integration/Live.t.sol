// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {PayIn} from "../../src/interfaces/UnrigTypes.sol";

/// Self-check of the live fixture: all 13 contracts deploy, the eleven core contracts know each other, and a
/// real buy-in goes through.
contract LiveTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    uint256 constant T0 = 1_700_000_000;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        fund(BOB);
    }

    /// Each of the eleven core contracts (all but EarlyRewards and EcosystemFund) must know its neighbors.
    ///
    /// Any miswiring along this chain shows up as "some entry point always reverts after launch", which
    /// single-contract tests never see because they use stubs.
    function test_live_wiring() public view {
        // (1) Markets: nine neighbors
        assertEq(markets.ADMIN(), address(admin), "markets.ADMIN");
        assertEq(markets.SETTLEMENT(), address(settlement), "markets.SETTLEMENT");
        assertEq(markets.CLAIMS(), address(settlement), "CLAIMS points to the real Settlement");
        assertEq(markets.FACTORY(), address(factory), "markets.FACTORY");
        assertEq(markets.OUTCOME(), address(outcome), "markets.OUTCOME");
        assertEq(markets.TOKEN(), address(unrig), "markets.TOKEN");
        assertEq(markets.ORACLE(), address(oracle), "ORACLE is the real PriceOracle");
        assertEq(markets.STAKING(), address(staking), "markets.STAKING");
        assertEq(markets.CONVERTER(), address(conv), "markets.CONVERTER");

        // (2) Token / Admin / SovereignVoting
        (address gm,) = unrig.minterAt(0);
        assertEq(gm, address(markets), "genesis minter is this Markets");
        assertEq(admin.umaAdapter(), address(uma), "admin.umaAdapter");
        assertEq(voting.STAKING(), address(staking), "voting.STAKING");
        assertEq(voting.OUTCOME(), address(outcome), "voting.OUTCOME");

        // (3) Settlement
        assertEq(settlement.MARKETS(), address(markets), "settlement.MARKETS");
        assertEq(settlement.OUTCOME(), address(outcome), "settlement.OUTCOME");
        assertEq(settlement.ADMIN(), address(admin), "settlement.ADMIN");
        assertEq(settlement.CONVERTER(), address(conv), "settlement.CONVERTER");

        // (4) Outcome
        assertEq(outcome.MARKETS(), address(markets), "outcome.MARKETS");
        assertEq(outcome.ADMIN(), address(admin), "outcome.ADMIN");
        assertEq(outcome.VOTING(), address(voting), "outcome.VOTING");

        // (5) UmaAdapter: with `OUTCOME` miswired the resolution never comes back; with `MARKETS` miswired the
        //     assertion text names another contract's address, and UMA voters read the market text from there
        assertEq(uma.OUTCOME(), address(outcome), "uma.OUTCOME");
        assertEq(uma.MARKETS(), address(markets), "uma.MARKETS");
        assertEq(uma.WETH(), address(weth), "uma.WETH");

        // (6) Staking
        assertEq(staking.VOTING(), address(voting), "staking.VOTING");
        assertEq(staking.TOKEN(), address(unrig), "staking.TOKEN");

        // (7) Converter: these two addresses are the only callers allowed on its payout entry points; miswire them
        //     and every payout path is blocked
        assertEq(conv.MARKETS(), address(markets), "conv.MARKETS");
        assertEq(conv.STAKING(), address(staking), "conv.STAKING");
        assertEq(conv.USDC(), address(usdc), "conv.USDC");
        assertEq(conv.DAI(), address(stable), "conv.DAI");
        assertEq(conv.WETH(), address(weth), "conv.WETH");
        assertEq(conv.PSM(), address(psm), "conv.PSM");
        assertEq(conv.POCKET(), psm.pocket(), "pocket is read from the PSM at construction");

        // (8) MarketFactory
        assertEq(factory.MARKETS(), address(markets), "factory.MARKETS");
        assertEq(factory.ADMIN(), address(admin), "factory.ADMIN");
        assertEq(factory.TOKEN(), address(unrig), "factory.TOKEN");

        // (9) PriceOracle
        assertEq(oracle.FEED(), address(feed), "oracle.FEED");
        assertEq(oracle.POOL(), address(pool), "oracle.POOL");
        assertEq(oracle.POOL_ETH_TOKEN(), address(weth), "oracle.POOL_ETH_TOKEN");

        // (10) The eleven core addresses are pairwise distinct: one slip in address prediction makes two of them
        //      collide, and with a collision every check above can still look right
        address[11] memory all = [
            address(unrig),
            address(oracle),
            address(admin),
            address(staking),
            address(voting),
            address(outcome),
            address(uma),
            address(conv),
            address(settlement),
            address(markets),
            address(factory)
        ];
        for (uint256 i = 0; i < all.length; ++i) {
            assertTrue(all[i] != address(0), "none is the zero address");
            assertTrue(all[i].code.length > 0, "each one has code");
            for (uint256 j = i + 1; j < all.length; ++j) {
                assertTrue(all[i] != all[j], "the eleven addresses are pairwise distinct");
            }
        }
    }

    function test_live_price_source_is_real_and_sane() public view {
        uint256 usd = oracle.ethUsdValue(1e18);
        assertTrue(usd > 2900e18 && usd < 3100e18, "real price source gives about 3,000 USD/ETH");
    }

    function test_live_can_create_and_buy_in() public {
        uint40 start = uint40(block.timestamp);
        uint40 end = uint40(block.timestamp + 30 days);
        uint256 mid = createMarket(CREATOR, 0, start, end, 3);
        assertTrue(mid > 0, "market created");

        vm.warp(T0 + 1 hours);
        uint256 bob0 = stable.balanceOf(BOB);
        uint256 mk0 = stable.balanceOf(address(markets));
        uint256 held0 = unrig.heldOf(address(markets));

        vm.prank(BOB);
        markets.buyIn(mid, 0, 1_000e18, address(0), PayIn.STABLE);

        // The money really moved. `marketView(mid).totalPrincipal` is Markets' own ledger field, so asserting only
        // that would pass with the whole transfer-in deleted; the balances are what must be asserted.
        assertEq(bob0 - stable.balanceOf(BOB), 1_000e18, "trader is down 1,000");
        assertEq(stable.balanceOf(address(markets)) - mk0, 1_000e18, "Markets is up 1,000");
        assertEq(markets.marketView(mid).totalPrincipal, 1_000e18, "ledger matches too");

        // The reservation is pinned to WP Ch.6, "Total Supply and Issuance": `reserved = 10 × USD value of principal`.
        // For a STABLE market `_usd` returns the principal itself, so it is 10,000e18.
        // Asserting only `reserved > 0` would still pass with the factor changed to 3.
        assertEq(markets.marketView(mid).reserved, 10_000e18, unicode"reserved = 10 × 1,000");
        assertEq(unrig.heldOf(address(markets)) - held0, 10_000e18, "the real Token records the same amount as held");
    }

    /// ETH-denominated market: only here does `_usd` actually query PriceOracle.
    ///
    /// For an `assetIdx = 0` market `_usd` returns the principal itself and never touches PriceOracle.
    /// This test buys in 1 ETH, so the reservation must be `10 × ethUsdValue(1 ether)`, a number computed from the
    /// real feed and the real pool (about 29,998 × 1e18). WP Ch.6, "Total Supply and Issuance".
    function test_live_eth_market_reserves_through_the_real_oracle() public {
        uint40 start = uint40(block.timestamp);
        uint40 end = uint40(block.timestamp + 30 days);
        uint256 mid = createMarket(CREATOR, 1, start, end, 3);

        uint256 usd1 = oracle.ethUsdValue(1 ether);
        assertTrue(usd1 > 2900e18 && usd1 < 3100e18, "precondition: real price source gives about 3,000 USD/ETH");

        vm.warp(T0 + 1 hours);
        uint256 held0 = unrig.heldOf(address(markets));
        uint256 mkEth0 = address(markets).balance + weth.balanceOf(address(markets));

        vm.deal(BOB, 10 ether);
        vm.prank(BOB);
        markets.buyIn{value: 1 ether}(mid, 0, 1 ether, address(0), PayIn.ETH);

        assertEq(markets.marketView(mid).totalPrincipal, 1 ether, "principal recorded in ETH");
        assertEq(
            address(markets).balance + weth.balanceOf(address(markets)) - mkEth0,
            1 ether,
            "ETH actually reached Markets"
        );

        // The whole point of this test: the reservation is set by PriceOracle
        assertEq(markets.marketView(mid).reserved, 10 * usd1, unicode"reserved = 10 × ethUsdValue(principal)");
        assertEq(unrig.heldOf(address(markets)) - held0, 10 * usd1, "the real Token records the same amount as held");
        assertTrue(
            10 * usd1 > 29_000e18,
            "right order of magnitude: about 30,000 tokens, not 10 (which is what pricing ETH at 1 USD would give)"
        );
    }
}
