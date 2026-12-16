// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../../base/TestBase.sol";
import {DeploySplit} from "../../base/DeploySplit.sol";
import {ISovereignVoting} from "../../../src/interfaces/ISovereignVoting.sol";
import {ClassifyFirst} from "../../../src/interfaces/UnrigErrors.sol";

/// Regression test for MT-01 in the Measure Twice audit report: on a zero-length span within one second, the slow
/// path of staking settlement credits the boost (the capped part to owed, the excess over the cap to poolOwed), and
/// if it stops on that span it reports held.
///
/// Runs on the split layout as deployed (DeploySplit, 18 deployments). Times are relative to deployment (U0 = 0,
/// per(t) = t / 1 day). Every staking step goes through the real entry points, with two substitutions:
///   (1) `vm.prank(voting)` calls `StakeVote.setVoteEscrow` to register a ballot; in the deployed system
///       SovereignVoting.commit makes this call;
///   (2) `vm.mockCall` makes SovereignVoting report "U revealed, option 1 won" for MID_A, and report key G's global
///       aggregate as (win 100e18, loss 50e18). In the real flow U commits two votes and in the reveal phase reveals
///       only the winning option of MID_A; SovereignVoting accumulates periodAgg(G) from those two votes. At G's
///       window start the global ledger uses it to write the 99x boost into cut.D.
///   MID_B and MID_C are not mocked: SovereignVoting reports them as not revealed by default, so they are classified
///   LOSS; G2's aggregate defaults to (0, 0).
///
/// State: on a single key G, U has one winning vote (W = 100e18) and one losing vote (coef = 50e18), with the stake
/// lowered to S = 100e18; Hmax + Lmax = 150e18 > S ⇒ slow path. Within one second U settles once, then V unstakes
/// everything, which brings cut.D down to U's weight 10,000e18 (= 100e18 + 99·100e18) while carry stays the same
/// ⇒ at the next settlement A jumps by k = ⌊carry / cut.D⌋ with t1 == nowTs.
///
/// All expected values are computed by hand in closed form (none is read from contract output):
///   on the zero-length segment Lc = 50e18, cap = S − Lc = 50e18, mm = min(W, cap) = 50e18,
///   pp = min(W, S) − mm = 50e18; owed increase = (S − Σcoef)·k + 99·mm·k, poolOwed increase = 99·pp·k.
/// Before the fix these tests fail: on this span cr = pl = 0 and only (S − Σcoef)·k is credited.
contract SameSecondSlowSplitTest is TestBase, DeploySplit {
    address constant U = address(0xA11CE);
    address constant V = address(0xB0B);

    uint256 constant DAY = 1 days;
    uint256 constant T30D = 30 days;
    uint256 constant P = 1e18;

    uint96 constant U_STAKE = 1000e18;
    uint96 constant V_STAKE = 1_000_000e18;
    uint96 constant AMT_A = 100e18; // voted correctly ⇒ W = 100e18
    uint96 constant AMT_B = 50e18; // not revealed ⇒ LOSS ⇒ coef = 50e18
    uint96 constant AMT_C = 10e18; // second key; not ready until classified
    uint96 constant S_FINAL = 100e18;

    uint256 constant MID_A = 1;
    uint256 constant MID_B = 2;
    uint256 constant MID_C = 3;
    uint256 constant MID_D = 4;

    uint256 D0; // first whole-day boundary after deployment

    function setUp() public {
        deployBatch();
        D0 = (block.timestamp / DAY + 1) * DAY;
        vm.prank(address(ecoFund));
        unrig.transfer(U, uint256(U_STAKE));
        vm.prank(address(ecoFund));
        unrig.transfer(V, uint256(V_STAKE) + 1_000e18);
        vm.prank(U);
        unrig.approve(address(fund), type(uint256).max);
        vm.prank(V);
        unrig.approve(address(fund), type(uint256).max);
        // MID_A: U revealed option 1, and option 1 won
        vm.mockCall(
            address(voting),
            abi.encodeWithSelector(ISovereignVoting.ballotOf.selector, MID_A, U),
            abi.encode(AMT_A, true, uint8(1))
        );
        vm.mockCall(
            address(voting),
            abi.encodeWithSelector(ISovereignVoting.verdictOf.selector, MID_A),
            abi.encode(false, uint8(1))
        );
    }

    /// Global aggregate of key G: (win, loss) = (AMT_A, AMT_B)
    function _mockAgg(uint32 g) internal {
        vm.mockCall(
            address(voting), abi.encodeWithSelector(ISovereignVoting.periodAgg.selector, g), abi.encode(AMT_A, AMT_B)
        );
    }

    // ----- Timeline (relative to D0) -----
    // D0: both stake (U's checkpoint must be earlier than the 72-hour look-back point at registration)
    // D0+10d: register MID_A, MID_B; reveal deadline R = D0+12d ⇒ key G = per(R),
    //         window [bnd(G+1), bnd(G+31)) = [D0+13d, D0+43d)
    // D0+13d+100: classify (G ready), inject 30 days' worth of stablecoin (released at 1 wei per second from the
    //             next boundary, D0+14d)
    function _keys() internal {
        vm.warp(D0);
        vm.prank(U);
        fund.stake(U_STAKE, 10);
        vm.prank(V);
        fund.stake(V_STAKE, 10);

        vm.warp(D0 + 10 * DAY);
        uint40 R = uint40(D0 + 12 * DAY);
        _mockAgg(uint32(uint256(R) / DAY));
        vm.prank(address(voting));
        vote.setVoteEscrow(U, MID_A, AMT_A, R, 0, 10);
        vm.prank(address(voting));
        vote.setVoteEscrow(U, MID_B, AMT_B, R, 0, 10);

        vm.warp(D0 + 13 * DAY + 100);
        fund.classifyBallots(U, 10);
        stable.mint(address(ledger), T30D);
        ledger.inject(address(stable));
    }

    /// The MT-01 proof-of-concept scenario; returns k. At the end U has already settled in this second
    /// (lastAt == nowTs, aPaid from before the jump), V has left, and the jump is still to be settled.
    function _scenario() internal returns (uint256 k) {
        _keys();
        vm.prank(U);
        fund.unstake(U_STAKE - S_FINAL, 10); // S = 100e18; floor = coef = 50e18

        vm.warp(D0 + 14 * DAY + 20_000); // 20,000 wei released, carry = 20,000e18 < cut.D ⇒ A still 0
        vm.prank(V);
        fund.stake(1, 10);
        fund.classifyBallots(U, 10); // settle once in this second
        (uint256 ob, uint256 pb, uint40 lastAt,) = _snap(U);
        assertEq(uint256(lastAt), block.timestamp, "precondition: U already settled in this second (t1 == nowTs)");
        assertEq(ob, 0, "precondition: owed is 0 before the jump (A has stayed 0)");
        assertEq(pb, 0, "precondition: poolOwed is 0 before the jump");

        vm.prank(V);
        fund.unstake(V_STAKE + 1, 10);
        uint256 carry = ledger.assetRaw(0).carry;
        uint256 dNew = ledger.globalRaw().D;
        assertEq(carry, 20_000e18, "precondition: carry = 20,000e18");
        assertEq(dNew, uint256(S_FINAL) + 99 * uint256(AMT_A), unicode"precondition: cut.D = U's weight S + 99·W only");
        k = carry / dNew;
        assertEq(k, 2, "precondition: pending jump k = 2");
    }

    /// Proof-of-concept scenario: the boost on the zero-length segment is credited, the capped part to owed and the
    /// excess over the cap to poolOwed
    function test_poc_zero_span_credits_boost() public {
        uint256 k = _scenario(); // owed and poolOwed are both 0 before the jump (asserted in _scenario)
        uint256 ob = 0;
        uint256 pb = 0;

        fund.classifyBallots(U, 10); // same second, zero-length segment

        (uint256 oa, uint256 pa, uint40 lastAt, bool held) = _snap(U);
        uint256 S = S_FINAL;
        uint256 coef = AMT_B;
        uint256 cap = S - coef; // 50e18
        uint256 mm = AMT_A < cap ? AMT_A : cap; // 50e18
        uint256 pp = (AMT_A < S ? AMT_A : S) - mm; // 50e18
        assertEq((oa - ob) * P, (S - coef) * k + 99 * mm * k, unicode"owed increase = (S − coef)·k + 99·mm·k");
        assertEq(pa - pb, 99 * pp * k, unicode"poolOwed increase = 99·pp·k");
        // ledger units (×P) / wei: owed increase 10,000e18 / 10,000 wei (100e18 / 100 wei without the boost credit);
        // poolOwed increase 9,900e18 / 9,900 wei (0 / 0 without it)
        assertEq(
            oa - ob, 10_000, "owed increase = 10,000 wei (10,000e18 ledger units; 100 wei without the boost credit)"
        );
        assertEq(pa - pb, 9900e18, "poolOwed increase = 9,900e18 ledger units = 9,900 wei (0 without boost credit)");
        assertEq(uint256(lastAt), block.timestamp, "lastAt is still this second");
        assertFalse(held, "no key is not ready, so no stop");

        uint256 bal0 = stable.balanceOf(U);
        vm.prank(U);
        fund.claimReward(outDirect(), 10);
        assertEq(stable.balanceOf(U) - bal0, 10_000, "U receives 10,000 wei (100 without the boost credit)");
    }

    /// Two conservation checks. After the jump is settled, time is pushed until the release, the window-end
    /// re-injection and the pool re-injection have all run out; everyone is settled, then the books are reconciled.
    ///
    /// Dust bound = 8 wei, counted term by term:
    ///   · rounding in the formulas themselves: ⌊owed/P⌋ for two accounts (U, V), ⌊poolOwed/P⌋ for two, ⌊carry/P⌋
    ///     once; each off by < 1 wei, < 5 in total;
    ///   · rounding when amounts are written out: at key G's window end the losing-vote share is written as a
    ///     re-injection (`lossR·ΔA/P`, rounded down) once; U's pool is written as a re-injection (`_poolAmt` rounds
    ///     down by P, the remainder stays in poolOwed and is covered by the ⌊poolOwed/P⌋ above) once; U claims
    ///     (⌊owed/P⌋ paid, the remainder stays in owed) once; each off by < 1 wei, < 3 in total;
    ///   total < 8.
    /// Without the boost credit the gap is the lost boost, 99·mm·k + 99·pp·k = 99·(50e18 + 50e18)·2 = 19,800e18 ledger
    ///   units, i.e. 19,800 wei at P = 1e18 (9,900 capped + 9,900 excess over the cap), far above 8.
    function test_conservation_no_overpay_no_stuck() public {
        _scenario();
        fund.classifyBallots(U, 10); // the settlement on the zero-length segment
        vm.prank(U);
        fund.claimReward(outDirect(), 10);

        // the release runs out at D0+44d; key G's window ends at D0+43d; the window-end re-injection and the pool
        // re-injection each release over another 30 days
        vm.warp(D0 + 80 * DAY);
        fund.advance(type(uint32).max);
        fund.classifyBallots(U, 10);
        fund.classifyBallots(V, 10);
        vm.warp(D0 + 130 * DAY);
        fund.advance(type(uint32).max);
        // the stored carry only runs to the last cut write; V staking 1 wei makes the global ledger record the carry
        // as of now (cut.D grows, A does not jump)
        vm.prank(V);
        fund.stake(1, 10);
        fund.classifyBallots(U, 10);
        fund.classifyBallots(V, 10);

        uint256 injected = ledger.assetRaw(0).injected;
        uint256 paidOut = ledger.assetRaw(0).paidOut;
        uint256 carryP = ledger.assetRaw(0).carry / P;
        (uint256 oU, uint256 pU,,) = _snap(U); // oU, oV are already ⌊owed/P⌋
        (uint256 oV, uint256 pV,,) = _snap(V);
        uint256 debts = oU + oV + pU / P + pV / P;
        log("injected", injected);
        log("paidOut", paidOut);
        log("sum floor(owed/P)", oU + oV);
        log("sum floor(poolOwed/P)", pU / P + pV / P);
        log("floor(carry/P)", carryP);

        assertEq(injected, T30D, "precondition: this was the only injection");
        assertEq(
            stable.balanceOf(address(ledger)),
            injected - paidOut,
            unicode"precondition: balance = injected − paid out"
        );
        assertTrue(ledger.globalRaw().D > 0, "precondition: total stake stayed above 0 (no orphaned amounts)");

        // no overpayment
        assertLe(
            paidOut + debts,
            injected,
            unicode"no overpayment: paidOut + Σ⌊owed/P⌋ + Σ⌊poolOwed/P⌋ ≤ injected"
        );
        // nothing stuck
        uint256 stuck = injected - paidOut - debts - carryP;
        log("stuck = injected - paidOut - debts - floor(carry/P)", stuck);
        assertLe(stuck, 8, unicode"nothing stuck: only rounding dust left (≤ 8 wei); 19,800 without boost credit");
    }

    // ----- Stopping on a zero-length segment: must report held -----

    /// Stop scenario: besides key G (win 100e18, loss 50e18), U has a second key G2 that is not classified
    /// (MID_C 10e18, reveal deadline D0+15d, window from D0+16d). U keeps 1000e18 staked until T2, so on every
    /// segment before T2 H + Lc = 160e18 ≤ S and nothing stops.
    /// In second T2: U settles first (without classifying), then unstakes 900e18 (S = 100e18), V unstakes everything
    /// ⇒ A jumps by k. On the zero-length segment anyUnready holds and H + Lc = 100e18 + 60e18 > 100e18 ⇒ stop.
    function _scenarioHeld() internal returns (uint256 k) {
        _keys();
        vm.prank(address(voting));
        vote.setVoteEscrow(U, MID_C, AMT_C, uint40(D0 + 15 * DAY), 0, 0);

        vm.warp(D0 + 16 * DAY + 20_000); // released 2 days + 20,000 s = 192,800 wei, A still 0
        vm.prank(V);
        fund.stake(1, 10);
        fund.classifyBallots(U, 0); // settle up to this second, no classification
        (,, uint40 lastAt, bool held0) = _snapN(U, 0);
        assertEq(uint256(lastAt), block.timestamp, "precondition: U fully settled up to this second");
        assertFalse(held0, "precondition: no earlier segment stops (S = 1000e18)");

        vm.prank(U);
        fund.unstake(U_STAKE - S_FINAL, 0); // floor = 50e18 + 10e18
        vm.prank(V);
        fund.unstake(V_STAKE + 1, 10);
        uint256 carry = ledger.assetRaw(0).carry;
        uint256 dNew = ledger.globalRaw().D;
        assertEq(carry, 192_800e18, "precondition: carry = 192,800e18");
        assertEq(
            dNew,
            uint256(S_FINAL) + 99 * uint256(AMT_A),
            "precondition: cut.D = U's weight (G2 not ready, no boost from it)"
        );
        k = carry / dNew;
        assertEq(k, 19, "precondition: pending jump k = 19");
    }

    /// When settlement stops, boostSnapshot reports held = true, lastAt stays at this second, and nothing is credited
    function test_zero_span_stop_boostSnapshot_reports_held() public {
        _scenarioHeld();
        (bool held, uint40 stopAt, uint256 p0,) = _boostSnap(U);
        assertTrue(held, "stopped on a zero-length segment: held must be true (false before the fix)");
        assertEq(uint256(stopAt), block.timestamp, "the stop point is this second");
        assertEq(p0, 0, "poolOwed unchanged when stopped");
        (uint256 o,,, bool held2) = _snapN(U, 0);
        assertTrue(held2, "settleAndRevert without classification also reports held");
        assertEq(o, 0, "owed unchanged when stopped (the 1x part also waits for the next settlement)");
    }

    /// Once stopped, stake in the same second must revert with ClassifyFirst (no classification)
    function test_zero_span_stop_stake_classify_first() public {
        _scenarioHeld();
        vm.prank(U);
        vm.expectRevert(ClassifyFirst.selector);
        fund.stake(1, 0);
    }

    /// Once stopped, unstake in the same second must revert with ClassifyFirst
    function test_zero_span_stop_unstake_classify_first() public {
        _scenarioHeld();
        vm.prank(U);
        vm.expectRevert(ClassifyFirst.selector);
        fund.unstake(1, 0);
    }

    /// Once stopped, a vote (ballot registration) in the same second must revert with ClassifyFirst
    function test_zero_span_stop_vote_classify_first() public {
        _scenarioHeld();
        vm.prank(address(voting));
        vm.expectRevert(ClassifyFirst.selector);
        vote.setVoteEscrow(U, MID_D, 1e18, uint40(block.timestamp + 36 hours), 0, 0);
    }

    /// After classification, settling again in the same second credits the boost under the point test
    /// (`sB < nowTs && nowTs < eB`). MID_C not revealed ⇒ LOSS ⇒ G2 ready, coef = 10e18 (a LOSS classification
    /// credits nothing to owed). Lc = 50e18 + 10e18 = 60e18, cap = 40e18, mm = 40e18, pp = 60e18.
    function test_zero_span_stop_then_classify_credits() public {
        uint256 k = _scenarioHeld();
        fund.classifyBallots(U, 10);
        (uint256 o, uint256 p, uint40 lastAt, bool held) = _snap(U);
        uint256 S = S_FINAL;
        uint256 lc = uint256(AMT_B) + AMT_C;
        uint256 cap = S - lc;
        uint256 mm = AMT_A < cap ? AMT_A : cap;
        uint256 pp = (AMT_A < S ? AMT_A : S) - mm;
        assertFalse(held, "no stop after classification");
        assertEq(uint256(lastAt), block.timestamp, "lastAt is this second");
        assertEq(o * P, (S - lc) * k + 99 * mm * k, unicode"owed = (S − Σcoef)·k + 99·mm·k");
        assertEq(p, 99 * pp * k, unicode"poolOwed = 99·pp·k");
    }

    /// The stop does not leave the account stuck: settling in the next second without classifying is still held (the
    /// normal segment [t1, t1 + 1) stops at t1); classifying then clears it.
    /// One wei is released in that second: carry goes from 2,800e18 to 2,801e18, still below cut.D = 10,000e18, so A
    /// does not move and the increase comes only from the jump k.
    function test_zero_span_stop_next_second_still_held_then_classify_clears() public {
        uint256 k = _scenarioHeld();
        uint256 t = block.timestamp;
        (bool held0,,,) = _boostSnap(U);
        assertTrue(held0, "precondition: stopped in the same second");

        vm.warp(t + 1);
        (uint256 o1, uint256 p1, uint40 lastAt1, bool held1) = _snapN(U, 0);
        assertTrue(held1, "next second, no classification: still held");
        assertEq(uint256(lastAt1), t, "stop point still t1");
        assertEq(o1, 0, "owed unchanged");
        assertEq(p1, 0, "poolOwed unchanged");
        vm.prank(U);
        vm.expectRevert(ClassifyFirst.selector);
        fund.stake(1, 0);

        fund.classifyBallots(U, 10);
        _assertCleared(k, t + 1);
    }

    /// Cleared after classification: owed = (S − Σcoef)·k + 99·mm·k, poolOwed = 99·pp·k (Σcoef = 60e18, cap = 40e18)
    function _assertCleared(uint256 k, uint256 at) internal {
        (uint256 o, uint256 p, uint40 lastAt, bool held) = _snap(U);
        uint256 S = S_FINAL;
        uint256 lc = uint256(AMT_B) + AMT_C;
        uint256 mm = AMT_A < S - lc ? AMT_A : S - lc;
        assertFalse(held, "cleared after classification");
        assertEq(uint256(lastAt), at, "lastAt reaches this second");
        assertEq(o * P, (S - lc) * k + 99 * mm * k, unicode"owed = (S − Σcoef)·k + 99·mm·k");
        assertEq(p, 99 * ((AMT_A < S ? AMT_A : S) - mm) * k, unicode"poolOwed = 99·pp·k");
    }

    // ----- Helpers -----

    /// Snapshot from settleAndRevert (runs the real `_settleFlush`, then reverts):
    /// (owed0/P, raw poolOwed0, lastAt, held).
    /// Every expected value in this file is a whole multiple of 1e18 and owed is 0 before the jump, so owed0/P is the
    /// owed increase / P with no loss of precision.
    function _snap(address user) internal returns (uint256 owedWei, uint256 pool0, uint40 lastAt, bool held) {
        return _snapN(user, 10);
    }

    /// Same, with classification budget n (the stop tests use 0: settle only, no classification)
    function _snapN(address user, uint32 n)
        internal
        returns (uint256 owedWei, uint256 pool0, uint40 lastAt, bool held)
    {
        try fund.settleAndRevert(user, n) {
            revert("settleAndRevert did not revert");
        } catch (bytes memory data) {
            require(data.length >= 4 + 11 * 32, "unexpected revert from settleAndRevert");
            lastAt = uint40(_word(data, 1));
            owedWei = _word(data, 2);
            pool0 = _word(data, 4);
            held = _word(data, 10) != 0;
        }
    }

    function _boostSnap(address user) internal returns (bool held, uint40 stopAt, uint256 p0, uint256 p1) {
        try fund.boostSnapshot(user) {
            revert("boostSnapshot did not revert");
        } catch (bytes memory data) {
            require(data.length >= 4 + 4 * 32, "unexpected revert from boostSnapshot");
            held = _word(data, 0) != 0;
            stopAt = uint40(_word(data, 1));
            p0 = _word(data, 2);
            p1 = _word(data, 3);
        }
    }

    function _word(bytes memory data, uint256 i) internal pure returns (uint256 v) {
        assembly {
            v := mload(add(add(data, 0x24), mul(i, 0x20)))
        }
    }
}
