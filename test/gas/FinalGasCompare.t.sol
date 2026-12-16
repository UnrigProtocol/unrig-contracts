// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {DeploySplit} from "../base/DeploySplit.sol";
import {IMarkets} from "../../src/interfaces/IMarkets.sol";
import {PayIn, PayOut, ClaimItem, ItemKind, MarketMeta} from "../../src/interfaces/UnrigTypes.sol";

/// Gas measurement on a fixed scenario set over the split layout as deployed (DeploySplit: MarketsSplit from the
/// via-IR build, everything else as in the deployment table); markets, amounts, times and promoter use are fixed.
/// Each test measures one external call (`gasleft()` before and after) and logs `[gas] name used=…`;
/// no assertions beyond setup.
contract FinalGasCompareTest is TestBase, DeploySplit {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant DAVE = address(0xDA7E);
    address constant PROMO = address(0x9201);
    uint256 constant X = 1_000e18;

    uint256 mid;
    uint40 END;

    function setUp() public {
        vmS2.warp(1_700_000_000);
        deployBatch();
        vmS2.prank(ADMIN_OWNER);
        admin.setNewMarketsStopped(false);
        _fundUser(CREATOR);
        _fundUser(BOB);
        _fundUser(CAROL);
        _fundUser(DAVE);
        vmS2.prank(PROMO);
        admin.registerPromoter();
        END = uint40(block.timestamp + 30 days);
        string[] memory labels = new string[](3);
        labels[0] = "A";
        labels[1] = "B";
        labels[2] = "C";
        vmS2.prank(CREATOR);
        mid = factory.createMarket(
            0,
            uint40(block.timestamp),
            END,
            "gas market",
            "gas market rules",
            labels,
            PayIn.STABLE,
            MarketMeta(bytes2(0), 0, 0, new bytes2[](0), new string[](0), "")
        );
    }

    function _fundUser(address who) internal {
        stable.mint(who, 100_000_000e18);
        vmS2.prank(who);
        stable.approve(address(conv), type(uint256).max);
    }

    function _m() internal view returns (IMarkets) {
        return IMarkets(marketsSplit);
    }

    function _g(string memory name, uint256 used) internal pure {
        log(string.concat("[gas] ", name, " used=", _u(used)));
    }

    // ───── Shared scenario: BOB buys option 0, CAROL buys option 1 through the promoter ─────
    // (DAVE's buy of option 2 and full exit are in test_gas_exit_full.)
    function _buyIns() internal {
        vmS2.warp(block.timestamp + 1 hours);
        vmS2.prank(BOB);
        _m().buyIn(mid, 0, X, address(0), PayIn.STABLE);
        vmS2.prank(CAROL);
        _m().buyIn(mid, 1, X, PROMO, PayIn.STABLE);
    }

    function _lock() internal {
        vmS2.warp(uint256(END) + 1 hours);
        vmS2.prank(CREATOR);
        outcome.report(mid, 0, PayIn.STABLE);
        vmS2.warp(uint256(END) + 14 hours);
        _m().finalizeOption(mid, 0);
        _m().finalizeOption(mid, 1);
        feed.setRound(9, 3000e8, block.timestamp, block.timestamp, 9);
    }

    function _claimOne(address who, uint8 kind, uint256 a, uint256 b) internal returns (uint256 used) {
        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(kind, mid, a, b);
        vmS2.prank(who);
        uint256 g = gasleft();
        settlement.claim(items, PayOut(false, false));
        used = g - gasleft();
    }

    // ═════ Buy-in ═════

    function test_gas_buyIn_first_in_market() public {
        vmS2.warp(block.timestamp + 1 hours);
        vmS2.prank(BOB);
        uint256 g = gasleft();
        _m().buyIn(mid, 0, X, address(0), PayIn.STABLE);
        _g("buyIn first in market (cold)", g - gasleft());
    }

    function test_gas_buyIn_same_key_again() public {
        _buyIns();
        vmS2.warp(block.timestamp + 1 hours);
        vmS2.prank(BOB);
        uint256 g = gasleft();
        _m().buyIn(mid, 0, X, address(0), PayIn.STABLE);
        _g("buyIn same key again", g - gasleft());
    }

    function test_gas_buyIn_with_promoter() public {
        vmS2.warp(block.timestamp + 1 hours);
        vmS2.prank(BOB);
        _m().buyIn(mid, 0, X, address(0), PayIn.STABLE);
        vmS2.prank(CAROL);
        uint256 g = gasleft();
        _m().buyIn(mid, 1, X, PROMO, PayIn.STABLE);
        _g("buyIn with promoter (new option)", g - gasleft());
    }

    // ═════ Exit ═════

    function test_gas_exit_partial() public {
        _buyIns();
        vmS2.warp(block.timestamp + 1 hours);
        vmS2.prank(BOB);
        uint256 g = gasleft();
        _m().exit(mid, 0, 0, X / 4, 0, PayOut(false, false));
        _g("exit partial", g - gasleft());
    }

    function test_gas_exit_full() public {
        _buyIns();
        vmS2.warp(block.timestamp + 1 hours);
        vmS2.prank(DAVE);
        _m().buyIn(mid, 2, X, address(0), PayIn.STABLE);
        vmS2.warp(block.timestamp + 1 hours);
        vmS2.prank(DAVE);
        uint256 g = gasleft();
        _m().exit(mid, 2, 0, X, 0, PayOut(false, false));
        _g("exit full", g - gasleft());
    }

    // ═════ Settlement and claims (during the early stage) ═════

    function test_gas_settle() public {
        _buyIns();
        _lock();
        uint256 g = gasleft();
        settlement.settle(mid);
        _g("settle (early stage)", g - gasleft());
    }

    function test_gas_claim_trader() public {
        _buyIns();
        _lock();
        settlement.settle(mid);
        _g("claim trader (with early rewards)", _claimOne(BOB, uint8(ItemKind.POSITION), 0, 0));
    }

    function test_gas_claim_creator() public {
        _buyIns();
        _lock();
        settlement.settle(mid);
        _g("claim creator fee (with early rewards)", _claimOne(CREATOR, uint8(ItemKind.CREATOR_FEE), 0, 0));
    }

    function test_gas_claim_promoter() public {
        _buyIns();
        _lock();
        settlement.settle(mid);
        _g("claim promoter referral (with early rewards)", _claimOne(PROMO, uint8(ItemKind.REFERRAL), 1, 0));
    }

    /// Token's tally.minted is the low 128 bits of slot 3
    function _setMinted(uint256 v) internal {
        uint256 raw = uint256(vmS2.load(address(unrig), bytes32(uint256(3))));
        vmS2.store(address(unrig), bytes32(uint256(3)), bytes32(((raw >> 128) << 128) | v));
    }

    function test_gas_settle_crossing_line() public {
        _buyIns();
        _lock();
        _setMinted(1_000_000_000e18 - 1e18);
        uint256 g = gasleft();
        settlement.settle(mid);
        _g("settle crossing the 1B line", g - gasleft());
    }

    function test_gas_settle_after_stage() public {
        _buyIns();
        _lock();
        _setMinted(1_000_000_000e18);
        earlyRewards.markStageEnd();
        uint256 g = gasleft();
        settlement.settle(mid);
        _g("settle after early stage", g - gasleft());
    }

    function test_gas_claim_trader_after_stage() public {
        _buyIns();
        _lock();
        _setMinted(1_000_000_000e18);
        earlyRewards.markStageEnd();
        settlement.settle(mid);
        _g("claim trader (no early rewards)", _claimOne(BOB, uint8(ItemKind.POSITION), 0, 0));
    }

    function test_gas_early_rewards_claim() public {
        _buyIns();
        _lock();
        _setMinted(1_000_000_000e18 - 1e18); // this settlement crosses the line and ends the early stage
        settlement.settle(mid);
        _claimOne(BOB, uint8(ItemKind.POSITION), 0, 0);
        vmS2.warp(block.timestamp + 30 days);
        uint256 g = gasleft();
        earlyRewards.claim(BOB);
        _g("EarlyRewards.claim first (month 1)", g - gasleft());
        vmS2.warp(block.timestamp + 30 days);
        g = gasleft();
        earlyRewards.claim(BOB);
        _g("EarlyRewards.claim again (month 2)", g - gasleft());
    }
}
