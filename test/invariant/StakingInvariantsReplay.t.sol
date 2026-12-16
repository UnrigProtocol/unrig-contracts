// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {StakingInvariantsTest} from "./StakingInvariants.t.sol";

/// Replays an 11-step shrunk sequence verbatim.
/// Diagnostic: logs the fund-flow terms of both assets after every step.
contract StakingInvariantsReplayTest is StakingInvariantsTest {
    function _line(string memory tag, uint256 a) internal view {
        uint256 debts = _owedSum(a) + _poolSum(a);
        uint256 sched = stk.xSchedTotal(a);
        uint256 rel = stk.xRel(a);
        uint256 bal = _bal(a);
        (uint128 injected, uint128 paidOut) = stk.xFlow(a);
        uint256 lhs = rel <= sched ? debts + (sched - rel) : type(uint256).max;
        log(string.concat(tag, " a=", _u(a), " bal"), bal);
        log("   lhs", lhs);
        if (lhs > bal) log("   *** OVER by", lhs - bal);
        else log("   margin", bal - lhs);
        log("   owed", _owedSum(a));
        log("   pool", _poolSum(a));
        log("   sched", sched);
        log("   rel", rel);
        log("   injected", uint256(injected));
        log("   paidOut", uint256(paidOut));
        log("   carry", stk.xCarry(a));
        log("   cutD", uint256(stk.xCutD()));
        log("   ts", block.timestamp);
    }

    function _both(string memory tag) internal view {
        _line(tag, 0);
        _line(tag, 1);
    }

    function test_repro_the_11_step_shrink() public {
        _both("s00");
        h.hStake(49399, 500000000);
        _both("s01_hStake");
        h.hInject(
            2777624313379173317943480566824848712013723916096689301847144666802921, 1128697643732787322693232477895
        );
        _both("s02_hInject");
        h.hVotingRound(80000000000000000000000);
        _both("s03_hVotingRound");
        h.hJumpPastBoundary(9714, true);
        _both("s04_hJumpPastBoundary");
        h.hClassify(86, 1480995815);
        _both("s05_hClassify");
        h.hUnstake(24751903239938346117170816502002726860, 295135545350918025388038479647818623886038);
        _both("s06_hUnstake");
        h.hStake(
            23528232689998742536306422878899423495044845522106306386494,
            3346461490107518929318769688424905900511886315404950414847933548186
        );
        _both("s07_hStake");
        h.hStake(
            2500000000000000000000000001, 24440054405305269366569402256811496959409073762505157381672968839269610695613
        );
        _both("s08_hStake");
        h.hWarp(2209112592004208185948464358755353081191327215797027286604995833);
        _both("s09_hWarp");
        h.hClassify(91, 31853899698501571402653359427138);
        _both("s10_hClassify");
        h.hClaim(22855233639819579931543848754101658);
        _both("s11_hClaim");

        // Finally, the fund-coverage assertion from StakingInvariants.t.sol (the `≤` form of I8 there, without the
        // `carry/P` term)
        for (uint256 a = 0; a < 2; ++a) {
            uint256 debts = _owedSum(a) + _poolSum(a);
            uint256 sched = stk.xSchedTotal(a);
            uint256 rel = stk.xRel(a);
            assertLe(rel, sched, "released prefix sum <= total scheduled");
            assertLe(debts + (sched - rel), _bal(a), "owed + unreleased <= balance");
        }
    }
}
