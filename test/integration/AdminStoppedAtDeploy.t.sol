// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {DeploySplit} from "../base/DeploySplit.sol";
import {Vm} from "../base/Vm.sol";
import {Admin} from "../../src/Admin.sol";
import {PayIn, MarketMeta} from "../../src/interfaces/UnrigTypes.sol";

/// New market creation is stopped at deploy (`newMarketsStopped` is true).
///
/// The Admin constructor sets `newMarketsStopped` to true and emits `NewMarketsStoppedSet(true)`. Deployment runs
/// the 18 steps with no separate step to stop new markets; once every check passes, the Admin owner multisig calls
/// `setNewMarketsStopped(false)` to resume market creation.
/// Checked here on the split layout that is deployed (DeploySplit, 18 steps): stopped right after deployment, no
/// market can be created before the owner resumes creation, markets can be created after, and only the owner can
/// resume it.
/// An implementation without that line in the constructor fails the tests in this file.
contract AdminStoppedAtDeployTest is TestBase, DeploySplit {
    address constant CREATOR = address(0xC0);
    address constant STRANGER = address(0x5AAA);
    bytes32 constant STOPPED_SET = keccak256("NewMarketsStoppedSet(bool)");

    function setUp() public {
        vmS2.warp(1_700_000_000);
        deployBatch();
        stable.mint(CREATOR, 1_000_000e18);
        vmS2.prank(CREATOR);
        stable.approve(address(conv), type(uint256).max);
    }

    function _create() internal returns (uint256) {
        string[] memory labels = new string[](2);
        labels[0] = "A";
        labels[1] = "B";
        vmS2.prank(CREATOR);
        return factory.createMarket(
            0,
            uint40(block.timestamp),
            uint40(block.timestamp + 1 days),
            "t",
            "d",
            labels,
            PayIn.STABLE,
            MarketMeta(bytes2(0), 0, 0, new bytes2[](0), new string[](0), "")
        );
    }

    /// Right after deployment (all 18 steps sent, nobody touched the switch in between) new markets are stopped
    function test_stopped_right_after_the_18_step_deployment() public view {
        assertTrue(admin.newMarketsStopped(), "newMarketsStopped() == true after deployment");
    }

    /// Before the owner resumes creation, createMarket reverts with NewMarketsStopped
    function test_createMarket_reverts_before_release() public {
        vmS2.expectRevert(abi.encodeWithSignature("NewMarketsStopped()"));
        _create();
    }

    /// Only the owner can resume creation: a stranger and the deployer both revert with NotOwner, and new markets
    /// stay stopped
    function test_only_owner_can_release() public {
        vmS2.prank(STRANGER);
        vmS2.expectRevert(abi.encodeWithSignature("NotOwner()"));
        admin.setNewMarketsStopped(false);
        vmS2.prank(address(deployer));
        vmS2.expectRevert(abi.encodeWithSignature("NotOwner()"));
        admin.setNewMarketsStopped(false);
        assertTrue(admin.newMarketsStopped(), "a non-owner cannot resume creation");
    }

    /// Once the owner multisig resumes creation, markets can be created
    function test_owner_releases_then_markets_can_be_created() public {
        vmS2.prank(ADMIN_OWNER);
        admin.setNewMarketsStopped(false);
        assertTrue(!admin.newMarketsStopped(), "false after resuming");
        uint256 mid = _create();
        assertEq(mid, 1, "first market after resuming has mid = 1");
    }

    /// The constructor emits NewMarketsStoppedSet(true), so off-chain indexers see the state from deployment on
    function test_constructor_emits_stopped_true() public {
        vmS2.recordLogs();
        Admin a = new Admin(address(0xA1), address(0xA2), address(0xA3), address(0xA4));
        Vm.Log[] memory logs = vmS2.getRecordedLogs();
        uint256 hits;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter == address(a) && logs[i].topics[0] == STOPPED_SET) {
                assertTrue(abi.decode(logs[i].data, (bool)), "event argument = true");
                ++hits;
            }
        }
        assertEq(hits, 1, "constructor emits NewMarketsStoppedSet(true) exactly once");
        assertTrue(a.newMarketsStopped(), "a freshly deployed Admin has new markets stopped");
    }
}
