// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {PayIn} from "../../src/interfaces/UnrigTypes.sol";

/// The Ecosystem Fund goes through stake → commit → reveal on the real deployment (WP Ch.6, "Ecosystem Fund": the
/// fund stakes part of its tokens and takes part in Community Sovereign Voting).
///
/// Real Token, real Staking, real Community Sovereign Voting contract, real Outcome: the fund stakes, commits and
/// reveals from its own address, and its voting allowance comes from its own stake (the balance 3 days earlier,
/// 10% per market), the same as any holder. Only released tokens can be staked.
contract EcosystemFundLiveTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    uint256 constant T0 = 1_700_000_000;
    uint96 constant STAKE = 50_000_000e18; // half of the tranche 1 release
    uint96 constant VOTE = 1_000_000e18; // ≤ 10% × STAKE
    bytes32 constant SALT = keccak256("eco");

    uint40 END;
    uint256 mid;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        fund(BOB);
        END = uint40(T0 + 30 days);
        mid = createMarket(CREATOR, 0, uint40(T0), END, 3);
        vm.warp(T0 + 1 hours);
        vm.prank(BOB);
        markets.buyIn(mid, 0, 1_000e18, address(0), PayIn.STABLE);
    }

    function _refresh() internal {
        feed.setRound(uint80(block.timestamp), 3000e8, block.timestamp, block.timestamp, uint80(block.timestamp));
    }

    function test_fund_stakes_commits_and_reveals_on_the_real_chain() public {
        // Tranche 1 (100M) is released at deploy: at most that 100M may be staked
        assertEq(ecoFund.released(), 100_000_000e18, "precondition: tranche 1 released");
        vm.prank(FUND_OPERATOR);
        vm.expectRevert(
            abi.encodeWithSignature(
                "ExceedsReleased(uint256,uint256)", uint256(100_000_000e18) + 1, uint256(100_000_000e18)
            )
        );
        ecoFund.stake(uint96(100_000_000e18 + 1), 0);
        vm.prank(FUND_OPERATOR);
        ecoFund.stake(STAKE, 0);
        assertEq(unrig.balanceOf(address(staking)), STAKE, "$UNRIG really moved into the staking pool");
        assertEq(ecoFund.staked(), STAKE, "staked");

        // Nobody ever reports on the market ⟹ the commit phase [E+120h, E+144h) opens on its own
        vm.warp(uint256(END) + 121 hours);
        _refresh();
        bytes32 h = keccak256(abi.encode(block.chainid, address(voting), mid, address(ecoFund), uint8(0), SALT));
        vm.prank(FUND_OPERATOR);
        ecoFund.commit(mid, h, VOTE, 0);
        (uint96 amt, bool revealed,) = voting.ballotOf(mid, address(ecoFund));
        assertEq(uint256(amt), uint256(VOTE), "the voter is the fund itself; allowance from the fund's stake");
        assertFalse(revealed, "not revealed during the commit phase");

        vm.warp(uint256(END) + 145 hours);
        _refresh();
        vm.prank(FUND_OPERATOR);
        ecoFund.reveal(mid, 0, SALT);
        (, revealed,) = voting.ballotOf(mid, address(ecoFund));
        assertTrue(revealed, "reveal succeeded");
        assertEq(uint256(voting.votesOf(mid, 0)), uint256(VOTE), "votes counted for option 0");

        vm.warp(uint256(END) + 170 hours);
        _refresh();
        (bool failed, uint8 winner) = voting.verdictOf(mid);
        assertFalse(failed, "votes cast, no tie: not a governance failure");
        assertEq(uint256(winner), 0, "option 0 wins");
        (uint8 st, uint8 result, uint8 src,) = outcome.resolution(mid);
        assertEq(uint256(st), 3, "LOCKED");
        assertEq(uint256(result), 0, "result 0");
        assertEq(uint256(src), 3, "result came from Community Sovereign Voting");
    }

    /// While the fund is staked and its votes are still locked in a commit, someone sends $UNRIG back to the fund:
    /// the surplus is exactly the amount sent back and can be swept; the staked and withdrawn records stay
    /// unchanged and the reveal goes through as usual; `available()` does not grow from the returned tokens.
    function test_surplus_swept_while_stake_is_locked_in_a_vote() public {
        vm.startPrank(FUND_OPERATOR);
        ecoFund.stake(STAKE, 0);
        ecoFund.withdraw(BOB, 5_000_000e18);
        vm.stopPrank();
        vm.warp(uint256(END) + 121 hours);
        _refresh();
        bytes32 h = keccak256(abi.encode(block.chainid, address(voting), mid, address(ecoFund), uint8(0), SALT));
        vm.prank(FUND_OPERATOR);
        ecoFund.commit(mid, h, VOTE, 0);
        uint256 av = ecoFund.available();
        assertEq(
            av,
            ecoFund.released() - uint256(STAKE) - 5_000_000e18,
            unicode"precondition: available = released − staked − withdrawn"
        );

        vm.prank(BOB);
        unrig.transfer(address(ecoFund), 2_000_000e18);
        assertEq(ecoFund.surplus(), 2_000_000e18, "surplus = the 2M sent back");
        assertEq(ecoFund.available(), av, "returned tokens do not increase available");
        vm.startPrank(FUND_OPERATOR);
        vm.expectRevert(
            abi.encodeWithSignature("ExceedsSurplus(uint256,uint256)", uint256(2_000_000e18) + 1, uint256(2_000_000e18))
        );
        ecoFund.sweep(address(unrig), BOB, 2_000_000e18 + 1);
        ecoFund.sweep(address(unrig), BOB, 2_000_000e18);
        vm.stopPrank();
        assertEq(ecoFund.surplus(), 0, "fully swept");
        assertEq(ecoFund.staked(), STAKE, "staked record unchanged");
        assertEq(ecoFund.withdrawn(), 5_000_000e18, "withdrawn record unchanged");
        assertEq(
            unrig.balanceOf(address(ecoFund)),
            2_500_000_000e18 - uint256(STAKE) - 5_000_000e18,
            unicode"balance = 2.5B − staked − withdrawn"
        );

        vm.warp(uint256(END) + 145 hours);
        _refresh();
        vm.prank(FUND_OPERATOR);
        ecoFund.reveal(mid, 0, SALT);
        assertEq(uint256(voting.votesOf(mid, 0)), uint256(VOTE), "reveal as usual");
    }

    /// A non-operator cannot vote for the fund, nor withdraw the fund's tokens
    function test_only_operator_can_vote_for_the_fund() public {
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSignature("NotOperator()"));
        ecoFund.commit(mid, bytes32(0), 1, 0);
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSignature("NotOperator()"));
        ecoFund.withdraw(BOB, 1);
    }
}
