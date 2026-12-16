// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {AuditBase} from "./AuditBase.sol";
import {PayIn, PayOut, ClaimItem, Receipt, ItemKind, Status, CommitItem} from "../../../src/interfaces/UnrigTypes.sol";
import {NotOperator, ExceedsReleased, ExceedsSurplus, ZeroAddress} from "../../../src/interfaces/UnrigErrors.sol";

/// EcosystemFund end to end, against the real Token / Staking / SovereignVoting / Markets.
/// Expected values follow WP Ch.6, "Ecosystem Fund": 25 installments of 100M, the first at deployment, then 100M
/// every full 30 days; only released $UNRIG can be staked, voted with or transferred out; the operator is set at
/// deployment and cannot be changed.
contract EcosystemFundRandomOpsTest is AuditBase {
    uint256 constant M100 = 100_000_000e18;
    uint256 constant TOTAL = 2_500_000_000e18;
    uint256 constant MONTH = 30 days;
    address constant OUTSIDER = address(0xBAD);
    address constant PARTNER = address(0x9A27);

    function setUp() public {
        _boot();
    }

    /// Invariants: staked + withdrawn ≤ released; the fund's balance ≥ everything not yet used (including unreleased)
    function _inv() internal view {
        assertLe(ecoFund.staked() + ecoFund.withdrawn(), ecoFund.released(), unicode"staked + withdrawn ≤ released");
        assertEq(ecoFund.available(), ecoFund.released() - ecoFund.staked() - ecoFund.withdrawn(), "available view");
        assertGe(
            unrig.balanceOf(address(ecoFund)),
            TOTAL - ecoFund.staked() - ecoFund.withdrawn(),
            "fund balance covers at least the unused part"
        );
        assertEq(
            staking.stakeOf(address(ecoFund)),
            ecoFund.staked(),
            "staked as recorded by the fund = actual stake in Staking"
        );
        // surplus = balance − (2.5B − withdrawn − staked)
        assertEq(
            ecoFund.surplus(),
            unrig.balanceOf(address(ecoFund)) - (TOTAL - ecoFund.staked() - ecoFund.withdrawn()),
            "surplus view"
        );
    }

    // ===== Release schedule =====

    function test_release_schedule_25_installments() public {
        assertEq(uint256(ecoFund.START()), T0, "START = deployment time");
        assertEq(unrig.balanceOf(address(ecoFund)), TOTAL, "all 2.5B in the fund at deployment");
        assertEq(ecoFund.released(), M100, "installment 1 released at deployment");
        for (uint256 k = 1; k <= 24; ++k) {
            vm.warp(T0 + k * MONTH - 1);
            assertEq(ecoFund.released(), k * M100, "nothing more before a full 30 days");
            vm.warp(T0 + k * MONTH);
            assertEq(ecoFund.released(), (k + 1) * M100, "another 100M every full 30 days");
        }
        vm.warp(T0 + 1000 * MONTH);
        assertEq(ecoFund.released(), TOTAL, "all 25 installments released; no further increase");
    }

    // ===== Access: all nine entry points accept only the operator =====

    function test_only_operator_on_every_entry() public {
        vm.startPrank(OUTSIDER);
        vm.expectRevert(NotOperator.selector);
        ecoFund.withdraw(OUTSIDER, 1);
        vm.expectRevert(NotOperator.selector);
        ecoFund.sweep(address(stable), OUTSIDER, 1);
        vm.expectRevert(NotOperator.selector);
        ecoFund.stake(1, 0);
        vm.expectRevert(NotOperator.selector);
        ecoFund.unstake(1, 0);
        vm.expectRevert(NotOperator.selector);
        ecoFund.claimReward(_out(), 0);
        vm.expectRevert(NotOperator.selector);
        ecoFund.commit(1, bytes32(uint256(1)), 1, 0);
        vm.expectRevert(NotOperator.selector);
        ecoFund.commitMany(new CommitItem[](0));
        vm.expectRevert(NotOperator.selector);
        ecoFund.withdrawCommit(1);
        vm.expectRevert(NotOperator.selector);
        ecoFund.reveal(1, 0, bytes32(0));
        vm.stopPrank();
        // the Token owner and the Admin owner (the same OWNER in Live) are not the operator either
        vm.expectRevert(NotOperator.selector);
        vm.prank(OWNER);
        ecoFund.withdraw(OWNER, 1);
        assertEq(
            ecoFund.OPERATOR(), FUND_OPERATOR, "operator = address given at deployment (immutable, no way to change it)"
        );
    }

    // ===== staked + withdrawn ≤ released, in various orders =====

    function test_staked_plus_withdrawn_never_exceeds_released() public {
        vm.startPrank(FUND_OPERATOR);
        // installment 1 (100M): stake 60M, withdraw 40M; exactly used up
        ecoFund.stake(uint96(60_000_000e18), 0);
        ecoFund.withdraw(PARTNER, 40_000_000e18);
        _inv();
        assertEq(ecoFund.available(), 0, "used up");
        vm.expectRevert(abi.encodeWithSelector(ExceedsReleased.selector, uint256(1), uint256(0)));
        ecoFund.stake(1, 0);
        vm.expectRevert(abi.encodeWithSelector(ExceedsReleased.selector, uint256(1), uint256(0)));
        ecoFund.withdraw(PARTNER, 1);
        // unstaking 10M ⟹ 10M usable again, no more
        ecoFund.unstake(uint96(10_000_000e18), 0);
        _inv();
        assertEq(ecoFund.available(), 10_000_000e18, "unstaked amount is usable again");
        vm.expectRevert(abi.encodeWithSelector(ExceedsReleased.selector, 10_000_000e18 + 1, 10_000_000e18));
        ecoFund.withdraw(PARTNER, 10_000_000e18 + 1);
        ecoFund.withdraw(PARTNER, 10_000_000e18);
        _inv();
        // unstaking more than staked: Staking reverts and the fund's records are unchanged
        vm.expectRevert();
        ecoFund.unstake(uint96(50_000_000e18 + 1), 0);
        assertEq(ecoFund.staked(), 50_000_000e18, "staked unchanged after the revert");
        // one installment later
        vm.warp(T0 + MONTH);
        assertEq(ecoFund.available(), M100, "installment 2: 100M");
        ecoFund.unstake(uint96(50_000_000e18), 0);
        ecoFund.stake(uint96(150_000_000e18), 0);
        _inv();
        assertEq(ecoFund.available(), 0, "used up again");
        vm.expectRevert(ZeroAddress.selector);
        ecoFund.withdraw(address(0), 0);
        vm.stopPrank();
        assertEq(unrig.balanceOf(PARTNER), 50_000_000e18, "withdrawn amount reached the recipient");
        assertEq(
            unrig.balanceOf(address(ecoFund)),
            TOTAL - 50_000_000e18 - 150_000_000e18,
            unicode"fund balance = total − withdrawn − staked"
        );
    }

    /// Fuzz: stake / unstake / withdraw / time passing in random order; the invariants always hold and anything out
    /// of range reverts. Two more operations: a transfer in from outside, and a sweep of the surplus;
    /// surplus = total transferred in − total swept, and neither changes available() (returned tokens do not raise
    /// the amount that can be staked).
    function test_invariant_under_random_ops(uint256 seed) public {
        uint256 t = T0;
        uint256 extra; // total transferred in − total swept
        for (uint256 i = 0; i < 24; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            uint256 op = seed % 6;
            uint256 amt = (seed >> 8) % (300_000_000e18) + 1;
            vm.startPrank(FUND_OPERATOR);
            if (op == 0) {
                if (amt > ecoFund.available()) vm.expectRevert();
                ecoFund.stake(uint96(amt), 0);
            } else if (op == 1) {
                if (amt > ecoFund.staked()) vm.expectRevert();
                ecoFund.unstake(uint96(amt), 0);
            } else if (op == 2) {
                if (amt > ecoFund.available()) vm.expectRevert();
                ecoFund.withdraw(PARTNER, amt);
            } else if (op == 3) {
                t += (seed >> 16) % (100 days);
                vm.warp(t);
            } else if (op == 4) {
                vm.stopPrank();
                uint256 bal = unrig.balanceOf(PARTNER);
                if (bal != 0) {
                    uint256 back = amt % bal + 1;
                    uint256 av = ecoFund.available();
                    vm.prank(PARTNER);
                    unrig.transfer(address(ecoFund), back);
                    extra += back;
                    assertEq(ecoFund.available(), av, "transfer in leaves available unchanged");
                }
                vm.startPrank(FUND_OPERATOR);
            } else {
                uint256 s = ecoFund.surplus();
                uint256 take = (seed >> 24) % 3 == 0 ? s : amt % (s + 2); // often s or s + 1 (out of range)
                uint256 av = ecoFund.available();
                if (take > s) {
                    vm.expectRevert(abi.encodeWithSelector(ExceedsSurplus.selector, take, s));
                    ecoFund.sweep(address(unrig), OUTSIDER, take);
                } else {
                    ecoFund.sweep(address(unrig), OUTSIDER, take);
                    extra -= take;
                }
                assertEq(ecoFund.available(), av, "sweep leaves available unchanged");
            }
            vm.stopPrank();
            assertEq(ecoFund.surplus(), extra, unicode"surplus = transferred in − swept");
            _inv();
        }
    }

    // ===== Voting: a wrong vote locks the stake, the books still add up; unstakable after the lock =====

    function test_vote_wrong_locks_stake_then_recovers() public {
        // the fund stakes 30M; 60M goes to BOB, who stakes it himself (larger vote)
        vm.startPrank(FUND_OPERATOR);
        ecoFund.stake(uint96(30_000_000e18), 0);
        ecoFund.withdraw(BOB, 60_000_000e18);
        vm.stopPrank();
        vm.startPrank(BOB);
        unrig.approve(address(staking), type(uint256).max);
        staking.stake(uint96(60_000_000e18), 0);
        vm.stopPrank();
        _inv();

        uint256 mid = createMarket(CREATOR, 0, START, END, 3);
        vm.warp(T0 + 1 hours);
        _buy(CAROL, mid, 0, X, address(0));
        _buy(DAVE, mid, 1, X, address(0));
        // no local report and no UMA ⟹ Community Sovereign Voting from hour 120
        vm.warp(uint256(END) + 120 hours + 1);
        bytes32 saltF = keccak256("fund");
        bytes32 saltB = keccak256("bob");
        bytes32 hF = keccak256(abi.encode(block.chainid, address(voting), mid, address(ecoFund), uint8(0), saltF));
        bytes32 hB = keccak256(abi.encode(block.chainid, address(voting), mid, BOB, uint8(1), saltB));
        // at most 10% of the available allowance per market: fund 3M, BOB 6M
        vm.prank(FUND_OPERATOR);
        vm.expectRevert();
        ecoFund.commit(mid, hF, uint96(3_000_000e18 + 1), 8);
        vm.prank(FUND_OPERATOR);
        ecoFund.commit(mid, hF, uint96(3_000_000e18), 8);
        vm.prank(BOB);
        voting.commit(mid, hB, uint96(6_000_000e18), 8);
        vm.warp(uint256(END) + 144 hours + 1);
        vm.prank(FUND_OPERATOR);
        ecoFund.reveal(mid, 0, saltF);
        vm.prank(BOB);
        voting.reveal(mid, 1, saltB);
        vm.warp(uint256(END) + 168 hours + 1);
        (uint8 st, uint8 res,,) = outcome.resolution(mid);
        assertEq(uint256(st), uint256(uint8(Status.LOCKED)), "precondition: the vote produced a result");
        assertEq(uint256(res), 1, "precondition: BOB's side wins");

        // the fund voted incorrectly: the 3M used in the vote is locked, the other 27M can be unstaked
        vm.startPrank(FUND_OPERATOR);
        vm.expectRevert();
        ecoFund.unstake(uint96(30_000_000e18), 8);
        assertEq(ecoFund.staked(), 30_000_000e18, "staked unchanged after the revert");
        ecoFund.unstake(uint96(27_000_000e18), 8);
        _inv();
        vm.expectRevert();
        ecoFund.unstake(uint96(1), 8);
        // unstake after the 30-day lock (aligned to period boundaries, so wait a bit longer); nothing is lost
        vm.warp(uint256(END) + 168 hours + 62 days);
        ecoFund.unstake(uint96(3_000_000e18), 8);
        vm.stopPrank();
        _inv();
        assertEq(ecoFund.staked(), 0, "all unstaked");
        assertEq(unrig.balanceOf(address(ecoFund)), TOTAL - 60_000_000e18, "a wrong vote only locks; nothing deducted");
    }

    // ===== Staking dividends: paid to the fund, taken out by the operator =====

    function test_dividends_reach_fund_and_operator_sweeps_them() public {
        vm.prank(FUND_OPERATOR);
        ecoFund.stake(uint96(50_000_000e18), 0);
        uint256 mid = createMarket(CREATOR, 0, START, END, 3);
        vm.warp(T0 + 1 hours);
        _buy(BOB, mid, 0, X, address(0));
        _buy(CAROL, mid, 1, X, address(0));
        _lockByCreator(mid, 0);
        settlement.settle(mid); // protocol fee 150 (15%) × 40% = 60 to the staking pool
        assertEq(stable.balanceOf(address(staking)), 60e18, "precondition: staking pool received 60");
        vm.warp(block.timestamp + 5 days);
        staking.advance(40);
        vm.prank(FUND_OPERATOR);
        ecoFund.claimReward(_out(), 8);
        uint256 got = stable.balanceOf(address(ecoFund));
        assertTrue(got > 0 && got <= 60e18, "dividends paid to the fund contract itself");
        // the operator moves the stablecoins out; the fund's own $UNRIG cannot leave via sweep
        // (only the surplus can, and it is 0 here)
        vm.startPrank(FUND_OPERATOR);
        ecoFund.sweep(address(stable), PARTNER, got);
        assertEq(stable.balanceOf(PARTNER), got, "dividends taken by the operator");
        vm.expectRevert(abi.encodeWithSelector(ExceedsSurplus.selector, uint256(1), uint256(0)));
        ecoFund.sweep(address(unrig), PARTNER, 1);
        // native ETH (when dividends are taken as ETH)
        vm.deal(address(ecoFund), 1 ether);
        ecoFund.sweep(address(0), PARTNER, 1 ether);
        vm.stopPrank();
        assertEq(PARTNER.balance, 1 ether, "ETH swept");
        _inv();
    }

    // ===== $UNRIG sent back to the fund or sent by mistake =====

    /// withdraw is capped at released − withdrawn − staked and `withdrawn` never decreases, so returned $UNRIG can
    /// never leave through withdraw; an implementation whose sweep rejects the token leaves it stuck forever.
    /// The surplus (balance − (2.5B − withdrawn − staked)) leaves through sweep, and 1 wei more reverts; the caps of
    /// withdraw and stake are unchanged.
    function test_unrig_sent_back_to_fund_can_be_swept() public {
        vm.startPrank(FUND_OPERATOR);
        ecoFund.withdraw(PARTNER, 30_000_000e18);
        vm.stopPrank();
        // the partner sends 10M back to the fund
        vm.prank(PARTNER);
        unrig.transfer(address(ecoFund), 10_000_000e18);
        assertEq(ecoFund.surplus(), 10_000_000e18, "surplus 10M");
        assertEq(ecoFund.available(), 70_000_000e18, "returned tokens do not raise available");
        // wait until all 25 installments are released, then withdraw everything allowed
        vm.warp(T0 + 30 * MONTH);
        vm.startPrank(FUND_OPERATOR);
        ecoFund.withdraw(PARTNER, TOTAL - 30_000_000e18);
        assertEq(ecoFund.withdrawn(), TOTAL, "all 2.5B withdrawn");
        assertEq(ecoFund.available(), 0, "available is 0");
        assertEq(unrig.balanceOf(address(ecoFund)), 10_000_000e18, "the returned 10M is still in the fund");
        // withdraw and stake still cannot touch it
        vm.expectRevert(abi.encodeWithSelector(ExceedsReleased.selector, uint256(1), uint256(0)));
        ecoFund.withdraw(PARTNER, 1);
        vm.expectRevert(abi.encodeWithSelector(ExceedsReleased.selector, uint256(1), uint256(0)));
        ecoFund.stake(1, 0);
        // sweep can, capped at exactly the surplus
        vm.expectRevert(abi.encodeWithSelector(ExceedsSurplus.selector, 10_000_000e18 + 1, 10_000_000e18));
        ecoFund.sweep(address(unrig), PARTNER, 10_000_000e18 + 1);
        ecoFund.sweep(address(unrig), PARTNER, 10_000_000e18);
        vm.stopPrank();
        assertEq(unrig.balanceOf(address(ecoFund)), 0, "fund balance is zero");
        assertEq(ecoFund.surplus(), 0, "surplus is 0");
        assertEq(ecoFund.withdrawn(), TOTAL, "withdrawn not changed by sweep");
        _inv();
    }
}
