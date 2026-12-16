// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, MarketsStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {Outcome} from "../../src/Outcome.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";
import {BoostKey, KeyRaw, PayOut} from "../../src/interfaces/UnrigTypes.sol";
import {PreviewQuota} from "../../src/interfaces/UnrigErrors.sol";

/// LateClassifyBoost.t.sol's result "two late keys, one 100·W top-up each, gives 1 + 99n" rests on a premise that
/// is never asserted directly: the deduction during the pending period is made per key. That test only infers it
/// from "LATE after the top-up == EARLY". This file measures the deduction itself, and adds three configurations
/// that test does not run: serial late classification, only one key late, and whether a held stop actually happens.
///
/// It also shores up the weakest link in that test's non-degeneracy argument, which uses the `lastAt` read after
/// the call returns to prove the `t1` used in `_classifyApply`. That step does not hold in general:
/// `StakingPersonal._settleAndClassify` is `held = _settle(); ... _classifyMatured(); if (held) held = _settle();`,
/// so on a stop, classification uses the stop point while the value read after the call is nowTs.
/// The return value does not prove it either: the `held` returned by `classifyBallots` comes from the second
/// settlement. Stop → classify → key becomes ready → the second settlement runs to the end, and the return is
/// still `false` (`test_held_stop_then_late_classify` does exactly this: it stops, and the return value is false).
/// Only two things actually pin `t1`, and this file uses both:
///   (1) first call `classifyBallots(u, 0)` in the same second (settle only, budget = 0, nothing classified; on a
///       stop the second settlement stops at the same point, so `held == false` from this call can be trusted),
///       then classify right after: the `_settle` in that call returns early, so `t1` must equal nowTs;
///   (2) write the top-up as an exact to-the-wei equality `Δowed == 100·W·(aPaid − aAt(g+1))`, with `aPaid` the
///       value read in the previous step. If the equality holds, it confirms `t1`, the multiplier and both ends.
/// To trigger a stop on purpose, `held` has to be read through the bare `xSettle`
/// (`test_held_stop_then_late_classify` does this).
contract LateClassifyDeductionTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address constant LATE = address(0x1A7E);
    address constant EARLY = address(0xEA71);
    address constant PLAIN = address(0xB1A1);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 constant BIG = 10_000_000e18;
    uint256 constant W1 = 1_000_000e18;
    uint256 constant W2 = 900_000e18;
    uint256 constant SP = 3_000_000e18;
    uint256 constant INJ = 6_000_000e18;
    uint256 U0;
    uint256 base;
    bytes32 constant SALT = keccak256("late-classify");

    uint32 kg1;
    uint32 kg2;
    uint256 sOwed;
    uint256 sPaid;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        base = U0 + 210 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        markets = new MarketsStub();
        unrig = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0 = new ERC20Mock("DAI", "DAI", 18);
        a1 = new ERC20Mock("WETH", "WETH", 18);

        address predicted = _addr(address(this), vm.getNonce(address(this)) + 2);
        stk = new StakingOracleHarness(
            StakingCfg({
                voting: predicted,
                token: address(unrig),
                asset0: address(a0),
                asset1: address(a1),
                converter: address(0xC0f7),
                ledger: address(0),
                staking: address(0),
                u0: U0,
                minterIndex: 0
            })
        );
        o = new Outcome(address(markets), address(admin), predicted);
        voting = new SovereignVoting(address(stk), address(o), U0);
        assertEq(address(voting), predicted, "voting");

        unrig.transfer(LATE, 2 * BIG);
        unrig.transfer(EARLY, 2 * BIG);
        unrig.transfer(PLAIN, 2 * SP);
        _stake(LATE, uint96(BIG));
        _stake(EARLY, uint96(BIG));
        _stake(PLAIN, uint96(SP));
    }

    function _stake(address u, uint96 amt) internal {
        vm.startPrank(u);
        unrig.approve(address(stk), type(uint256).max);
        stk.stake(amt, 0);
        vm.stopPrank();
    }

    function _addr(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _sel(bytes memory ret) internal pure returns (bytes4 s) {
        if (ret.length < 4) return bytes4(0);
        assembly { s := mload(add(ret, 0x20)) }
    }

    function _h(uint256 mid, address v, uint8 opt) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), mid, v, opt, SALT));
    }

    function _openMarket(uint256 mid, uint256 nowTs) internal {
        markets.setBrief(mid, CREATOR, uint40(nowTs - 121 hours), 3, uint40(nowTs - 200 hours));
    }

    function _previewQuota(address v, uint256 mid) internal returns (uint256 q) {
        (,,, uint40 st) = markets.brief(mid);
        (bool ok, bytes memory ret) = address(stk)
            .call(abi.encodeWithSignature("previewQuota(address,uint256,uint40,uint32)", v, mid, st, type(uint32).max));
        assertFalse(ok, "preview always reverts");
        assertEq(_sel(ret), PreviewQuota.selector, "the revert is PreviewQuota");
        assembly { q := mload(add(ret, 0x24)) }
    }

    function _previewBoost(address u) internal returns (BoostKey[] memory keys, uint256 tw) {
        (bool ok, bytes memory ret) = address(stk).call(abi.encodeWithSignature("previewBoost(address)", u));
        assertFalse(ok, "preview always reverts");
        bytes memory body;
        assembly {
            body := add(ret, 4)
            mstore(body, sub(mload(ret), 4))
        }
        (keys,,, tw,,) = abi.decode(body, (BoostKey[], bool, uint40, uint256, uint256, uint256));
    }

    function _bnd(uint256 k) internal view returns (uint256) {
        return U0 + k * DELTA;
    }

    function _per(uint256 t) internal view returns (uint256) {
        return (t - U0) / DELTA;
    }

    function _lastAt(address u) internal view returns (uint256) {
        (, uint40 l) = stk.xAcct1(u);
        return uint256(l);
    }

    function _aPaid0(address u) internal view returns (uint256 v) {
        (v,) = stk.xAPaid(u);
    }

    function _owed0(address u) internal view returns (uint256 v) {
        (v,) = stk.xOwed(u);
    }

    function _aAt0(uint32 k) internal view returns (uint256 v) {
        (v,) = stk.xAAt(k);
    }

    function _claim(address u) internal returns (uint256) {
        uint256 p = a0.balanceOf(u);
        vm.prank(u);
        stk.claimReward(PayOut(false, false), type(uint32).max);
        return a0.balanceOf(u) - p;
    }

    function _warp(uint256 t) internal {
        vm.warp(t);
        stk.advance(type(uint32).max);
    }

    /// Settle only, classify nothing (budget = 0). The `held` from this call can be trusted: nothing classified
    /// ⇒ state unchanged ⇒ the second settlement can only stop at the same point, so the returned `held` is the
    /// first one's (see the file header)
    function _settleOnly(address u) internal {
        (, bool held) = stk.classifyBallots(u, 0);
        assertFalse(held, "non-degenerate: this settlement did not stop (held == false), lastAt really reached nowTs");
        assertEq(_lastAt(u), block.timestamp, "non-degenerate: lastAt == now");
    }

    /// Shared two-key timeline: market 1 (R = base+48h, g = 212), market 2 (R = base+72h, g = 213);
    /// identical amounts and times for both voters; both only reveal, neither classifies.
    function _twoKeyTimeline() internal {
        _warp(base);
        a0.mint(address(stk), INJ);
        stk.inject(address(a0));
        assertEq(uint256(stk.xCutD()), 2 * BIG + SP, unicode"precondition: with no keys, cut.D == Σstake");

        _warp(base + 1 hours);
        _openMarket(1, base + 1 hours);
        assertEq(_previewQuota(LATE, 1), W1, "non-degenerate: first allowance = W1");
        vm.prank(LATE);
        voting.commit(1, _h(1, LATE, 1), uint96(W1), type(uint32).max);
        vm.prank(EARLY);
        voting.commit(1, _h(1, EARLY, 1), uint96(W1), type(uint32).max);

        _warp(base + 25 hours);
        _openMarket(2, base + 25 hours);
        assertEq(_previewQuota(LATE, 2), W2, "non-degenerate: second allowance = W2");
        vm.prank(LATE);
        voting.commit(2, _h(2, LATE, 1), uint96(W2), type(uint32).max);
        vm.prank(EARLY);
        voting.commit(2, _h(2, EARLY, 1), uint96(W2), type(uint32).max);

        kg1 = uint32(_per(base + 48 hours));
        kg2 = uint32(_per(base + 72 hours));
        assertEq(uint256(kg1), 212, "precondition: kg1 == 212");
        assertEq(uint256(kg2), 213, "precondition: kg2 == 213");
        assertTrue(kg1 != kg2, "non-degenerate: the two ballots fall in different keys");
        assertEq(
            uint256(stk.xKeyAt(LATE, 0)),
            uint256(kg1),
            "non-degenerate: keyList[0] == kg1 (the two ballots were not merged)"
        );
        assertEq(uint256(stk.xKeyAt(LATE, 1)), uint256(kg2), "non-degenerate: keyList[1] == kg2");
        uint32 tail = stk.xAcct2(LATE);
        assertEq(uint256(tail), 2, "non-degenerate: LATE has exactly two keys");
        assertEq(_bnd(uint256(kg1) + 1), base + 72 hours, "precondition: window 1 starts at base+72h");
        assertEq(_bnd(uint256(kg2) + 1), base + 96 hours, "precondition: window 2 starts at base+96h");

        _warp(base + 30 hours);
        vm.prank(LATE);
        voting.reveal(1, 1, SALT);
        vm.prank(EARLY);
        voting.reveal(1, 1, SALT);
        _warp(base + 50 hours);
        vm.prank(LATE);
        voting.reveal(2, 1, SALT);
        vm.prank(EARLY);
        voting.reveal(2, 1, SALT);
    }

    // ══════════════════════════════════════════════════════════════
    // 1. Measure the pending-period deduction directly: per key, or only once?
    //    The LateClassifyBoost test only infers this from "after the top-up == the early classifier"; it never
    //    measures the deduction itself. Over a span where both keys are pending and both windows are open:
    //      per key   ⇒ owed increase == (S − W1 − W2)·ΔA
    //      once only ⇒ owed increase == (S − W1)·ΔA or (S − max)·ΔA
    //    The two differ by W2·ΔA, which this test can measure.
    // ══════════════════════════════════════════════════════════════

    function test_pending_deduction_is_per_key() public {
        _twoKeyTimeline();

        // ── span 0: base+52h → base+60h, both pending but neither window open ⇒ nothing deducted ──
        _warp(base + 52 hours);
        _settleOnly(LATE);
        sOwed = _owed0(LATE);
        sPaid = _aPaid0(LATE);
        _warp(base + 60 hours);
        _settleOnly(LATE);
        {
            uint256 d0 = _aPaid0(LATE) - sPaid;
            assertTrue(d0 > 0, "non-degenerate: the accumulator really moved in span 0");
            assertEq(_owed0(LATE) - sOwed, BIG * d0, "span 0: windows not open, no deduction; weight = full stake S");
        }

        // ── span 1: base+80h → base+90h, only window 1 open ⇒ only W1 deducted ──
        _warp(base + 80 hours);
        _settleOnly(LATE);
        sOwed = _owed0(LATE);
        sPaid = _aPaid0(LATE);
        _warp(base + 90 hours);
        _settleOnly(LATE);
        {
            uint256 d1 = _aPaid0(LATE) - sPaid;
            assertTrue(d1 > 0, "non-degenerate: the accumulator really moved in span 1");
            assertTrue(base + 80 hours > _bnd(uint256(kg1) + 1), "precondition: window 1 is open in span 1");
            assertTrue(base + 90 hours <= _bnd(uint256(kg2) + 1), "precondition: window 2 is not yet open in span 1");
            assertEq(
                _owed0(LATE) - sOwed,
                (BIG - W1) * d1,
                "span 1: only key 1's W1, deducted from bnd(g1+1), the late top-up's lo = aAt(g1+1)"
            );
        }

        // ── span 2: base+100h → base+120h, both windows open (72h / 96h), neither key classified yet ──
        _warp(base + 100 hours);
        assertTrue(base + 100 hours > _bnd(uint256(kg1) + 1), "precondition: window 1 is open");
        assertTrue(base + 100 hours > _bnd(uint256(kg2) + 1), "precondition: window 2 is open");
        _settleOnly(LATE);
        assertFalse(stk.keyAt(LATE, 0).ready, "non-degenerate: key 1 still pending");
        assertFalse(stk.keyAt(LATE, 1).ready, "non-degenerate: key 2 still pending");
        assertEq(stk.keyAt(LATE, 0).W, 0, "non-degenerate: nothing classified");
        assertEq(stk.keyAt(LATE, 1).W, 0, "non-degenerate: nothing classified");
        assertEq(uint256(stk.keyAt(LATE, 0).c), W1, "non-degenerate: key 1's committed amount c == W1");
        assertEq(uint256(stk.keyAt(LATE, 1).c), W2, "non-degenerate: key 2's committed amount c == W2");
        sOwed = _owed0(LATE);
        sPaid = _aPaid0(LATE);

        // base+120h: still both pending, both windows open, stake unchanged
        _warp(base + 120 hours);
        _settleOnly(LATE);
        assertFalse(
            stk.keyAt(LATE, 0).ready && stk.keyAt(LATE, 1).ready, "non-degenerate: both keys still pending in this span"
        );
        assertEq(stk.stakeOf(LATE), BIG, "non-degenerate: stake unchanged in this span");

        uint256 dA = _aPaid0(LATE) - sPaid;
        uint256 dOwed = _owed0(LATE) - sOwed;
        assertTrue(dA > 0, "non-degenerate: the accumulator really moved, otherwise all three readings are 0");
        log("dA            ", dA);
        log("dOwed         ", dOwed);
        log("perKey  want  ", (BIG - W1 - W2) * dA);
        log("onceOnly want ", (BIG - W1) * dA);
        // Resolving power: the two hypotheses differ by W2·ΔA; in tokens that is this much
        assertTrue((W2 * dA) / 1e18 > 1e18, "non-degenerate: the two hypotheses differ by > 1 token, measurable");
        assertEq(
            dOwed,
            (BIG - W1 - W2) * dA,
            unicode"pending deduction is per key: both pending ⇒ weight is exactly S − W1 − W2, not S − W1"
        );
        assertTrue(dOwed != (BIG - W1) * dA, "counter-hypothesis: not deducted only once");
        assertTrue(dOwed != (BIG - W2) * dA, "counter-hypothesis: not only the smaller key deducted");

        // The span with only window 1 open (72h→96h) is S − W1 (span 1 above); here the window-start
        // accumulators are checked to be strictly increasing
        uint256 b1 = _aAt0(uint32(uint256(kg1) + 1));
        uint256 b2 = _aAt0(uint32(uint256(kg2) + 1));
        assertTrue(b2 > b1, "non-degenerate: accumulator at the two window starts strictly increasing");
    }

    // ══════════════════════════════════════════════════════════════
    // 2. Serial late classification: key 1 is classified late first, key 2 late much later.
    //    The LateClassifyBoost test only ran "both classified together in one call".
    // ══════════════════════════════════════════════════════════════

    function test_serial_late_classification() public {
        _twoKeyTimeline();

        // Control EARLY: both ballots classified before their window starts
        _warp(base + 55 hours);
        (, bool h1) = stk.classifyBallots(EARLY, type(uint32).max);
        assertFalse(h1, "non-degenerate: EARLY's first classification did not stop");
        assertTrue(base + 55 hours <= _bnd(uint256(kg1) + 1), "non-degenerate: EARLY key 1 late == false");
        _warp(base + 80 hours);
        (, bool h2) = stk.classifyBallots(EARLY, type(uint32).max);
        assertFalse(h2, "non-degenerate: EARLY's second classification did not stop");
        assertTrue(base + 80 hours <= _bnd(uint256(kg2) + 1), "non-degenerate: EARLY key 2 late == false");
        assertTrue(stk.keyAt(EARLY, 0).ready && stk.keyAt(EARLY, 1).ready, "non-degenerate: both EARLY keys ready");

        // LATE step 1: at base+100h classify only key 1 (budget = 1, one ballot per key)
        _warp(base + 100 hours);
        _settleOnly(LATE);
        sOwed = _owed0(LATE);
        uint256 raw1 = W1 * (_aPaid0(LATE) - _aAt0(uint32(uint256(kg1) + 1)));
        assertTrue(raw1 > 0, "non-degenerate: key 1's catch-up span is non-empty");
        (bool more, bool held) = stk.classifyBallots(LATE, 1);
        assertFalse(held, unicode"non-degenerate: classifying key 1 did not stop ⇒ t1 == base+100h");
        assertTrue(more, "non-degenerate: budget used up, key 2 not classified yet");
        assertTrue(stk.keyAt(LATE, 0).ready, "non-degenerate: key 1 ready");
        assertFalse(stk.keyAt(LATE, 1).ready, "non-degenerate: key 2 still pending");
        assertEq(stk.keyAt(LATE, 0).W, W1, "non-degenerate: key 1's W == W1");
        assertEq(stk.keyAt(LATE, 1).W, 0, "non-degenerate: key 2 has no W yet");
        assertTrue(base + 100 hours > _bnd(uint256(kg1) + 1), "non-degenerate: key 1 late == true");
        assertEq(_owed0(LATE) - sOwed, 100 * raw1, unicode"serial step 1: only key 1's 100·W1 top-up, not a wei more");

        // LATE step 2: classify key 2 at base+140h
        _warp(base + 140 hours);
        _settleOnly(LATE);
        sOwed = _owed0(LATE);
        uint256 raw2 = W2 * (_aPaid0(LATE) - _aAt0(uint32(uint256(kg2) + 1)));
        assertTrue(raw2 > 0, "non-degenerate: key 2's catch-up span is non-empty");
        (, bool held2) = stk.classifyBallots(LATE, type(uint32).max);
        assertFalse(held2, unicode"non-degenerate: classifying key 2 did not stop ⇒ t1 == base+140h");
        assertTrue(base + 140 hours > _bnd(uint256(kg2) + 1), "non-degenerate: key 2 late == true");
        assertTrue(stk.keyAt(LATE, 1).ready, "non-degenerate: key 2 ready");
        assertEq(stk.keyAt(LATE, 1).W, W2, "non-degenerate: key 2's W == W2");
        assertEq(_owed0(LATE) - sOwed, 100 * raw2, unicode"serial step 2: only key 2's 100·W2 top-up");

        // Matches the control to the wei
        (, bool h3) = stk.classifyBallots(EARLY, type(uint32).max);
        assertFalse(h3, "non-degenerate: the control is settled to the same moment");
        assertEq(_lastAt(LATE), _lastAt(EARLY), "non-degenerate: both settled to the same moment");
        assertTrue(_owed0(EARLY) > 0, "non-degenerate: the control's owed is not 0");
        assertEq(_owed0(LATE), _owed0(EARLY), "after serial late classification, owed == EARLY's to the wei");

        _warp(base + 144 hours);
        (BoostKey[] memory kL, uint256 twL) = _previewBoost(LATE);
        assertEq(kL.length, 2, "non-degenerate: both boosts active at once");
        assertEq(kL[0].clipped, 0, "non-degenerate: key 1 not capped");
        assertEq(kL[1].clipped, 0, "non-degenerate: key 2 not capped");
        assertEq(twL, BIG + 99 * (W1 + W2), "serial path is still 1 + 99n, not 200");

        uint256 gotL = _claim(LATE);
        uint256 gotE = _claim(EARLY);
        assertTrue(gotE > 0, "non-degenerate: the control really got paid");
        log("serial got L  ", gotL);
        log("serial got E  ", gotE);
        log("serial power  ", (W1 * (_aPaid0(LATE) - _aAt0(uint32(uint256(kg1) + 1)))) / 1e18);
        assertApproxAbs(gotL, gotE, 2, "real money: serial late and early classification pay out the same");
    }

    // ══════════════════════════════════════════════════════════════
    // 3. Only one key late: key 1 classified early, key 2 late.
    //    Shows the fixture can tell how many keys are late: if only one key took the late top-up in the
    //    "both late" test, its readings would look like this test's.
    // ══════════════════════════════════════════════════════════════

    function test_only_second_key_late() public {
        _twoKeyTimeline();

        // base+55h: only key 1's ballot has matured (R2 = base+72h not reached), so only key 1 can be classified
        _warp(base + 55 hours);
        (, bool h0) = stk.classifyBallots(LATE, type(uint32).max);
        assertFalse(h0, "non-degenerate: no stop");
        assertTrue(stk.keyAt(LATE, 0).ready, "non-degenerate: key 1 ready (classified early)");
        assertFalse(stk.keyAt(LATE, 1).ready, "non-degenerate: key 2 not ready yet");
        assertTrue(base + 55 hours <= _bnd(uint256(kg1) + 1), "non-degenerate: key 1 late == false");

        _warp(base + 140 hours);
        _settleOnly(LATE);
        sOwed = _owed0(LATE);
        uint256 raw1 = W1 * (_aPaid0(LATE) - _aAt0(uint32(uint256(kg1) + 1)));
        uint256 raw2 = W2 * (_aPaid0(LATE) - _aAt0(uint32(uint256(kg2) + 1)));
        assertTrue(raw1 > 0 && raw2 > 0, "non-degenerate: both spans non-empty");
        (, bool held) = stk.classifyBallots(LATE, type(uint32).max);
        assertFalse(held, unicode"non-degenerate: no stop ⇒ t1 == base+140h");
        uint256 d = _owed0(LATE) - sOwed;
        log("one-late dOwed", d);
        log("one-late 100W2", 100 * raw2);
        log("one-late 100W1", 100 * raw1);
        assertEq(d, 100 * raw2, unicode"only key 2 late: only the 100·W2 top-up");
        assertTrue(
            d != 100 * (raw1 + raw2),
            "resolving power: differs from the both-late reading, so the fixture can tell n apart"
        );

        // One early, one late: the weight is still 1 + 99·2
        _warp(base + 144 hours);
        (, uint256 twL) = _previewBoost(LATE);
        assertEq(twL, BIG + 99 * (W1 + W2), "mixed path: still 1 + 99n");
    }

    // ══════════════════════════════════════════════════════════════
    // 4. Late classification under a held stop. The late top-up in `_classifyApply` uses a bare `100 * k1.W`:
    //    neither `min(W_g, sEff)` nor the `S − Lc` cap applies.
    //    The argument is that the stop in `_slow` guards this path; here the stop is actually triggered:
    //    key 1 classified early and ready ⇒ coef = 0 ⇒ unstake down to stake == W2,
    //    so on the span where key 2 is pending H + Lc = W2 + W2 > S = W2 ⇒ settlement stops at 100h.
    //    Then key 2 is classified late at 140h: `t1` is the stop point 100h, not nowTs.
    //    If the bare 100·W went out of bounds on this path, this test would fail.
    // ══════════════════════════════════════════════════════════════

    function test_held_stop_then_late_classify() public {
        _twoKeyTimeline();

        _warp(base + 55 hours);
        stk.classifyBallots(LATE, type(uint32).max); // only key 1 has matured at this point
        stk.classifyBallots(EARLY, type(uint32).max);
        assertTrue(stk.keyAt(LATE, 0).ready, "non-degenerate: both voters' key 1 classified early and ready");
        assertTrue(stk.keyAt(EARLY, 0).ready, "non-degenerate: both voters' key 1 classified early and ready");
        assertFalse(stk.keyAt(LATE, 1).ready, "non-degenerate: key 2 still pending for both");

        _warp(base + 80 hours);
        stk.classifyBallots(EARLY, type(uint32).max); // control: key 2 also classified early (before 96h)
        assertTrue(stk.keyAt(EARLY, 1).ready, "non-degenerate: control's key 2 ready early");
        assertFalse(stk.keyAt(LATE, 1).ready, "non-degenerate: LATE's key 2 still pending");

        // base+100h: both unstake the same amount at the same time, down to stake == W2
        _warp(base + 100 hours);
        // maxClassify = 0: `unstake` passes it to `_settleAndClassify` as the classification budget, so with a
        // larger value key 2 would become ready right here and could never stop. Only 0 keeps it pending.
        vm.prank(LATE);
        stk.unstake(uint96(BIG - W2), 0);
        vm.prank(EARLY);
        stk.unstake(uint96(BIG - W2), 0);
        assertFalse(stk.keyAt(LATE, 1).ready, "non-degenerate: unstake did not also classify key 2");
        assertEq(stk.stakeOf(LATE), W2, "non-degenerate: LATE's stake == W2 after unstake");
        assertEq(stk.stakeOf(EARLY), W2, "non-degenerate: control's stake == W2 after unstake (same amount and time)");
        {
            (uint96 st1,) = stk.xAcct1(LATE);
            assertTrue(
                uint256(st1) < W1,
                unicode"non-degenerate: stake < W1 ⇒ a bare 100·W1 with no min would go out of bounds (resolving power)"
            );
        }

        // base+140h: LATE's settlement really stops
        _warp(base + 140 hours);
        uint256[2] memory A = stk.xSync();
        bool heldL = stk.xSettle(LATE, A, uint40(block.timestamp));
        assertTrue(heldL, "non-degenerate: LATE really hit the stop in _slow (held == true)");
        assertEq(
            _lastAt(LATE),
            base + 100 hours,
            "non-degenerate: the stop point is 100h; classification uses it as t1, not nowTs"
        );
        bool heldE = stk.xSettle(EARLY, A, uint40(block.timestamp));
        assertFalse(heldE, "non-degenerate: control has both keys ready, no stop");
        assertEq(_lastAt(EARLY), base + 140 hours, "non-degenerate: control settled to nowTs");

        // The top-up span at the stop point is non-empty: t1 = 100h > bnd(kg2+1) = 96h ⇒ late == true
        assertTrue(
            base + 100 hours > _bnd(uint256(kg2) + 1),
            unicode"non-degenerate: the stop point is after window 2's start ⇒ late == true"
        );
        sOwed = _owed0(LATE);
        uint256 raw2 = W2 * (_aPaid0(LATE) - _aAt0(uint32(uint256(kg2) + 1)));
        assertTrue(raw2 / 1e18 > 1e18, "non-degenerate: the top-up at the stop point is > 1 token, not empty");

        stk.classifyBallots(LATE, type(uint32).max);
        assertTrue(stk.keyAt(LATE, 1).ready, "non-degenerate: key 2 is ready");
        assertEq(stk.keyAt(LATE, 1).W, W2, "non-degenerate: key 2's W == W2");
        assertEq(_lastAt(LATE), base + 140 hours, "classify after the stop, then settle: the cursor reaches nowTs");
        // Note: the held returned by `classifyBallots` here already comes from the second settlement (= false);
        // it cannot prove that classification did not happen while stopped. The `xSettle` above is what proves
        // classification did happen while stopped.
        stk.classifyBallots(EARLY, type(uint32).max);
        assertTrue(_owed0(EARLY) > 0, "non-degenerate: the control's owed is not 0");
        assertEq(
            _owed0(LATE), _owed0(EARLY), "held path: after the late top-up, equal to the early classifier to the wei"
        );
        {
            (uint256 pl0,) = stk.xPoolOwed(LATE);
            (uint256 pe0,) = stk.xPoolOwed(EARLY);
            assertEq(pl0, pe0, "held path: poolOwed also equal to the wei");
        }

        _warp(base + 144 hours);
        (BoostKey[] memory kL, uint256 twL) = _previewBoost(LATE);
        (, uint256 twE) = _previewBoost(EARLY);
        assertEq(kL.length, 2, "non-degenerate: both boosts still active");
        log("held twL      ", twL);
        log("held twE      ", twE);
        assertEq(twL, twE, "held path: both voters read the same weight");
        assertEq(
            twL, W2 + 99 * (W2 + W2), unicode"held path: stake = W2 ⇒ both keys count min(W, stake) = W2, 1 + 99·2"
        );

        uint256 gotL = _claim(LATE);
        uint256 gotE = _claim(EARLY);
        log("held got L    ", gotL);
        log("held got E    ", gotE);
        assertTrue(gotE > 0, "non-degenerate: the control really got paid");
        assertApproxAbs(gotL, gotE, 2, "held path, real money: late classification gets no more than early");
    }
}
