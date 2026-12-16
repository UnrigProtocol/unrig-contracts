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
import {PayOut} from "../../src/interfaces/UnrigTypes.sol";
import {PreviewQuota} from "../../src/interfaces/UnrigErrors.sol";

/// Arithmetic-equivalence check of the late 100·W top-up: the expected value comes from the global fund chain,
/// not from comparing the implementation with itself.
///
/// `LateClassifyBoost.t.sol` already shows that a voter who classifies late gets the same net payout as one who
/// classifies early. That compares two paths through the same implementation; if both paths are wrong together,
/// it still passes.
/// This test uses an independent expected value instead, `I8`:
///   `Σ⌊owed/P⌋ + Σ⌊poolOwed/P⌋ + unreleased injections and re-injections + carry/P ≤ balance`
/// plus `owed ≤ Σreleased·P`. The personal ledger (`owed`) and the global fund ledger (release schedule, balance)
/// are two unrelated sets of storage: `StakingPersonal._addOwed` writes only `owed[u]` and never touches the
/// release schedule. So "can everyone's owed be covered by real tokens" is an external check on the `100` in the
/// late top-up (`_addOwed(u, 100 * uint256(k1.W), ...)` in `StakingPersonal._classifyApply`).
///
/// Three sources for the expected value (none of them the implementation):
///   1. `if nDone_g == nBallots_g: ready_g = true; if W_g>0 && t1>sB: owed += 100·W_g·(aE − aAt[g+1])`
///   2. `for k∈K: ... db += coef_k·(a1 − a0)`  (the deduction is summed per key, over the same index as the top-up)
///   3. I8; `owed ≤ Σreleased·P`
///
/// -- Why I8 can detect "one extra base credited" --
/// Each step of `A` adds `⌊(dR·P + carry)/D⌋`, where `D` is `cut.D`. Each segment of a user's owed is
/// "own weight × ΔA". So when "Σ own weights == D", I8 holds with equality; one extra base ⇒ Σ weights > D
/// ⇒ Σ owed exceeds the money released ⇒ I8's ≤ breaks.
/// This test does not rely on the argument alone: step 4 uses the fixture's `xSetOwed` to add one extra base to
/// owed by hand, and asserts that I8's left side then exceeds the balance by exactly that base, which shows the
/// equality in step 3 is not vacuous.
contract LateTopUpConserveTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address constant LATE = address(0x1A7E); // both keys are classified only after their windows have opened
    address constant PLAIN = address(0xB1A1); // stakes only, never votes

    address[2] V = [LATE, PLAIN];

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 constant P = 1e18;
    uint256 constant BIG = 10_000_000e18;
    uint256 constant W1 = 1_000_000e18;
    uint256 constant W2 = 900_000e18;
    uint256 constant SP = 3_000_000e18;
    uint256 constant INJ = 6_000_000e18;
    uint256 U0;
    uint256 base;
    bytes32 constant SALT = keccak256("late-conserve");

    uint32 kg1;
    uint32 kg2;
    uint256 gapPending; // while pending: distributed by the global ledger but not yet credited on the personal one
    uint256 ran;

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
        unrig.transfer(PLAIN, 2 * SP);
        _stake(LATE, uint96(BIG));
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
        assertFalse(ok, "previews always revert");
        assertEq(_sel(ret), PreviewQuota.selector, "the revert is PreviewQuota");
        assembly { q := mload(add(ret, 0x24)) }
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

    function _owed0(address u) internal view returns (uint256 v) {
        (v,) = stk.xOwed(u);
    }

    function _aPaid0(address u) internal view returns (uint256 v) {
        (v,) = stk.xAPaid(u);
    }

    function _warp(uint256 t) internal {
        vm.warp(t);
        stk.advance(type(uint32).max);
    }

    function _claim(address u) internal returns (uint256) {
        uint256 p = a0.balanceOf(u);
        vm.prank(u);
        stk.claimReward(PayOut(false, false), type(uint32).max);
        return a0.balanceOf(u) - p;
    }

    // ───── Left side of I8 / S′, built term by term ─────

    function _bal(uint256 a) internal view returns (uint256) {
        return a == 0 ? a0.balanceOf(address(stk)) : a1.balanceOf(address(stk));
    }

    function _owedSum(uint256 a) internal view returns (uint256 s) {
        for (uint256 i = 0; i < V.length; ++i) {
            (uint256 o0, uint256 o1) = stk.xOwed(V[i]);
            s += (a == 0 ? o0 : o1) / P;
        }
    }

    function _poolSum(uint256 a) internal view returns (uint256 s) {
        for (uint256 i = 0; i < V.length; ++i) {
            (uint256 q0, uint256 q1) = stk.xPoolOwed(V[i]);
            s += (a == 0 ? q0 : q1) / P;
        }
    }

    function _unreleased(uint256 a) internal view returns (uint256) {
        uint256 sched = stk.xSchedTotal(a);
        uint256 rel = stk.xRel(a);
        assertLe(rel, sched, "released prefix sum should not exceed the total scheduled");
        return sched - rel;
    }

    /// Settles everyone (without classifying; each test controls when classification happens), then returns the
    /// I8 gap `balance − lhs` (> 0 = money not yet credited to anyone; if ≤ breaks, the assertion here fails)
    function _settleAllAndGap(uint256 a) internal returns (uint256 gap) {
        stk.advance(type(uint32).max);
        uint256[2] memory aNow = stk.xSync();
        for (uint256 i = 0; i < V.length; ++i) {
            stk.xSettle(V[i], aNow, uint40(block.timestamp));
        }
        (, uint256[2] memory carryN, uint256[2] memory orphan) = stk.xAccNow();
        uint256 lhs = _owedSum(a) + _poolSum(a) + _unreleased(a) + carryN[a] / P + orphan[a];
        assertLe(lhs, _bal(a), "I8: recorded debt must not exceed the tokens held by the contract");
        ran += 1;
        return _bal(a) - lhs;
    }

    /// First half of S′ (holds at all times): `Σpaid + Σ⌊owed/P⌋ + Σ⌊poolOwed/P⌋ ≤ injected`
    function _checkS(string memory tag) internal view {
        for (uint256 a = 0; a < 2; ++a) {
            (uint128 injected, uint128 paidOut) = stk.xFlow(a);
            uint256 lhs = uint256(paidOut) + _owedSum(a) + _poolSum(a);
            assertLe(lhs, uint256(injected), string.concat(tag, " S' asset", _u(a)));
        }
    }

    // ══════════════════════════════════════════════════════════════
    // Two keys pending at once, both late, each going through the late top-up once in the same call.
    // I8 is checked throughout: before the top-up the gap is > 0; after it the gap is exactly zero, not a wei more.
    // ══════════════════════════════════════════════════════════════
    function test_late_topup_conserves_money() public {
        _warp(base);
        a0.mint(address(stk), INJ);
        stk.inject(address(a0));
        assertEq(uint256(stk.xCutD()), BIG + SP, unicode"precondition: with no keys, cut.D == Σ staked amount");
        assertEq(_settleAllAndGap(0), 0, "start: nothing pending, I8 holds with equality");

        // -- Two commits, on two different keys --
        _warp(base + 1 hours);
        _openMarket(1, base + 1 hours);
        assertEq(_previewQuota(LATE, 1), W1, "non-degenerate: first allowance is exactly W1");
        vm.prank(LATE);
        voting.commit(1, _h(1, LATE, 1), uint96(W1), type(uint32).max);

        _warp(base + 25 hours);
        _openMarket(2, base + 25 hours);
        assertEq(_previewQuota(LATE, 2), W2, "non-degenerate: second allowance is exactly W2");
        vm.prank(LATE);
        voting.commit(2, _h(2, LATE, 1), uint96(W2), type(uint32).max);

        kg1 = uint32(_per(base + 48 hours));
        kg2 = uint32(_per(base + 72 hours));
        assertTrue(kg1 != kg2, "non-degenerate: the two land on different keys");
        assertEq(_bnd(uint256(kg1) + 1), base + 72 hours, "precondition: window 1 start = base+72h");
        assertEq(_bnd(uint256(kg2) + 1), base + 96 hours, "precondition: window 2 start = base+96h");

        _warp(base + 30 hours);
        vm.prank(LATE);
        voting.reveal(1, 1, SALT);
        _warp(base + 50 hours);
        vm.prank(LATE);
        voting.reveal(2, 1, SALT);
        _checkS("after reveal");

        // -- Both windows open, nothing classified yet: the global ledger has counted the boost in D,
        //    but the personal ledger still deducts at 0x --
        _warp(base + 140 hours);
        assertEq(
            uint256(stk.xCutD()),
            BIG + 99 * (W1 + W2) + SP,
            "global ledger ignores personal classification: both boosts already applied"
        );
        stk.classifyBallots(LATE, 0); // n = 0: settle only, classify nothing
        assertEq(stk.keyAt(LATE, 0).W, 0, "non-degenerate: this step really classified nothing");
        assertEq(stk.keyAt(LATE, 1).W, 0, "non-degenerate: this step really classified nothing");
        assertFalse(stk.keyAt(LATE, 0).ready, "non-degenerate: key 1 not ready before the top-up");
        assertFalse(stk.keyAt(LATE, 1).ready, "non-degenerate: key 2 not ready before the top-up");

        gapPending = _settleAllAndGap(0);
        log("gap pending   ", gapPending);
        assertTrue(
            gapPending > 1e18,
            "non-degenerate: while pending, a large amount is credited to no one; the top-up must fill exactly this"
        );
        _checkS("pending");

        // -- Measure how much one extra base would add: this test's detection power --
        uint256 oneBaseRaw;
        {
            (uint256 b1,) = stk.xAAt(uint32(uint256(kg1) + 1));
            (uint256 b2,) = stk.xAAt(uint32(uint256(kg2) + 1));
            uint256 ap = _aPaid0(LATE);
            assertTrue(ap > b1 && ap > b2, unicode"non-degenerate: both top-up intervals non-empty, 100·W is not 0");
            oneBaseRaw = W1 * (ap - b1); // raw amount (×P) of one extra base on key 1
            assertTrue(
                oneBaseRaw / P > 1e18, "non-degenerate: one extra base is a sizeable amount, so I8 can detect it"
            );
        }
        log("one base (tok)", oneBaseRaw / P);

        // -- The top-up fires twice --
        uint256 owedBefore = _owed0(LATE);
        stk.classifyBallots(LATE, type(uint32).max);
        uint256 tL = _lastAt(LATE);
        assertTrue(tL > _bnd(uint256(kg1) + 1), "non-degenerate: key 1 late == true");
        assertTrue(tL > _bnd(uint256(kg2) + 1), "non-degenerate: key 2 late == true (both are late)");
        assertTrue(stk.keyAt(LATE, 0).ready && stk.keyAt(LATE, 1).ready, "non-degenerate: both keys ready");
        assertEq(stk.keyAt(LATE, 0).W, W1, "non-degenerate: key 1 W == W1");
        assertEq(stk.keyAt(LATE, 1).W, W2, "non-degenerate: key 2 W == W2");
        assertTrue(_owed0(LATE) > owedBefore, "non-degenerate: the top-up really added to owed");
        log("topped up(tok)", (_owed0(LATE) - owedBefore) / P);

        // -- Key point: after the top-up the gap is exactly zero --
        uint256 gapAfter = _settleAllAndGap(0);
        log("gap after     ", gapAfter);
        assertEq(
            gapAfter,
            0,
            unicode"conclusion: after one 100·W top-up per key, Σ personal ledger == released globally, zero gap. "
            unicode"One extra base would push the left side above the balance and I8's ≤ would fail first"
        );
        assertEq(
            _poolSum(0), 0, "non-degenerate: no boost was capped off at any point, so poolOwed did not absorb the gap"
        );
        _checkS("after top-up");

        // -- Detection power in practice: put one extra base into owed by hand and I8 breaks at once --
        {
            (uint256 o0, uint256 o1) = stk.xOwed(LATE);
            stk.xSetOwed(LATE, o0 + oneBaseRaw, o1);
            (, uint256[2] memory carryN, uint256[2] memory orphan) = stk.xAccNow();
            uint256 lhs = _owedSum(0) + _poolSum(0) + _unreleased(0) + carryN[0] / P + orphan[0];
            assertTrue(lhs > _bal(0), unicode"detection: with one extra base credited, I8's ≤ does break");
            assertEq(lhs - _bal(0), oneBaseRaw / P, "detection: the overshoot is exactly that one base");
            log("overdraw(tok) ", lhs - _bal(0));
            stk.xSetOwed(LATE, o0, o1); // restore
            assertEq(_owed0(LATE), o0, "restore: owed back to the measured value");
        }
        assertEq(_settleAllAndGap(0), 0, "after restoring, I8 still holds with equality");

        // -- Real tokens all the way: once everything is released and both have claimed, only dust should remain --
        _warp(base + 40 days);
        stk.classifyBallots(LATE, type(uint32).max);
        assertEq(_settleAllAndGap(0), 0, "after all windows end, I8 still holds with equality");
        uint256 gotL = _claim(LATE);
        uint256 gotP = _claim(PLAIN);
        assertTrue(gotL > 0 && gotP > 0, "non-degenerate: both actually received tokens");
        log("final got LATE", gotL);
        log("final got PLN ", gotP);
        _checkS("claimed");
        (uint128 injected, uint128 paidOut) = stk.xFlow(0);
        assertEq(uint256(injected), INJ, "total injected");
        assertLe(uint256(paidOut), uint256(injected), "paid out cannot exceed injected");
        assertEq(gotL + gotP, uint256(paidOut), "the two claims account for all of paidOut");
        assertApproxRel(uint256(paidOut), INJ, 10, "released over 30 days: almost all injected tokens were paid out");
        assertEq(_settleAllAndGap(0), 0, "after claiming, I8 equality holds (balance = owed left + unreleased)");
        assertGe(ran, 5, "non-degenerate: I8 really was checked several times");
    }

    // ══════════════════════════════════════════════════════════════
    // A late key with `W < c`: on the same key one ballot voted correctly and one was never revealed (LOSS).
    // While pending the key is deducted in full at `coef = c − X = c`; the top-up only adds `100·W`. The two are
    // not equal: the difference `c − W` is the losing ballot, which earns no staking dividend while locked
    // (WP Ch.5, "Rewards and Lock Penalties"), so that dividend is never topped up.
    // This test asks whether the global ledger deducts that "deducted and never topped up" amount in step
    // (`keyC.lossR`). If not ⇒ I8 is left with a permanent gap; if it deducts too much ⇒ I8's ≤ breaks.
    // ══════════════════════════════════════════════════════════════
    function test_late_topup_with_a_loss_ballot_in_the_same_key() public {
        uint256 amtW = 500_000e18; // the ballot that votes correctly
        uint256 amtL = 500_000e18; // the unrevealed ballot ⇒ LOSS

        _warp(base);
        a0.mint(address(stk), INJ);
        stk.inject(address(a0));
        assertEq(_settleAllAndGap(0), 0, "start: I8 holds with equality");

        // Open two markets at the same time ⇒ same R ⇒ same key
        _warp(base + 1 hours);
        _openMarket(1, base + 1 hours);
        _openMarket(2, base + 1 hours);
        assertGe(_previewQuota(LATE, 1), amtW, "non-degenerate: enough allowance for the first ballot");
        vm.prank(LATE);
        voting.commit(1, _h(1, LATE, 1), uint96(amtW), type(uint32).max);
        assertGe(_previewQuota(LATE, 2), amtL, "non-degenerate: enough allowance for the second ballot");
        vm.prank(LATE);
        voting.commit(2, _h(2, LATE, 1), uint96(amtL), type(uint32).max);

        kg1 = uint32(_per(base + 48 hours));
        assertEq(uint256(stk.keyAt(LATE, 0).g), uint256(kg1), "precondition: both ballots on the same key");
        assertEq(uint256(stk.keyAt(LATE, 0).nBallots), 2, "non-degenerate: two ballots on this key");
        assertEq(uint256(stk.keyAt(LATE, 0).c), amtW + amtL, "non-degenerate: c == sum of the two");
        assertEq(uint256(acct2KeyTail(LATE)), 1, "non-degenerate: only one key, not two");

        // Reveal only the first; the second is never revealed ⇒ LOSS at classification
        _warp(base + 30 hours);
        vm.prank(LATE);
        voting.reveal(1, 1, SALT);

        // Classify long after the window opened: late == true, the top-up fires once and adds only 100·W
        _warp(base + 140 hours);
        stk.classifyBallots(LATE, 0);
        assertEq(uint256(stk.keyAt(LATE, 0).W), 0, "non-degenerate: this step classified nothing");
        uint256 gapBefore = _settleAllAndGap(0);
        assertTrue(gapBefore > 1e18, "non-degenerate: while pending, the whole amount is deducted at 0x");

        uint256 owedBefore = _owed0(LATE);
        stk.classifyBallots(LATE, type(uint32).max);
        assertTrue(_lastAt(LATE) > _bnd(uint256(kg1) + 1), "non-degenerate: late == true");
        assertTrue(stk.keyAt(LATE, 0).ready, "non-degenerate: key is ready");
        assertEq(uint256(stk.keyAt(LATE, 0).W), amtW, "non-degenerate: W counts only the correct ballot, W < c");
        assertEq(uint256(stk.keyAt(LATE, 0).X), 0, "non-degenerate: no EXEMPT, X == 0");
        assertTrue(_owed0(LATE) > owedBefore, "non-degenerate: the top-up really added tokens");
        log("loss topped up", (_owed0(LATE) - owedBefore) / P);

        // The global ledger does not deduct the losing amount from D: `StakingGlobal._stepStart` only adds
        // `99·(addW − clipped)`, so the losing ballot's share is still distributed by D, and at the window end
        // `StakingGlobal._stepEnd` computes it as `lossR·ΔA/P` and re-injects it.
        // So the share the personal ledger refuses equals the share the global ledger will sweep back; that equation
        // is what this test pins.
        log("loss cut.D    ", uint256(stk.xCutD()));
        assertEq(
            uint256(stk.xCutD()),
            BIG + SP + 99 * amtW,
            unicode"global cut.D == staked + 99·addW (addW = min(SovereignVoting's w, c) = winning amount)"
        );

        uint256 gapAfter = _settleAllAndGap(0);
        uint256 lossShare;
        {
            (uint256 b0,) = stk.xAAt(uint32(uint256(kg1) + 1));
            lossShare = (amtL * (_aPaid0(LATE) - b0)) / P;
        }
        log("loss gap after", gapAfter);
        log("loss share    ", lossShare);
        assertTrue(lossShare > 1e18, "non-degenerate: the losing share is a sizeable amount, not 0 == 0");
        assertApproxAbs(
            gapAfter,
            lossShare,
            2,
            unicode"late key with W < c: after the 100·W top-up, the gap left in I8 is exactly the losing ballot's "
            unicode"zero-dividend share (re-injected by _stepEnd at window end): no extra base, losing share not topped up"
        );
        assertEq(_poolSum(0), 0, "non-degenerate: no boost was capped off");
        _checkS("after top-up with a losing ballot");

        _warp(base + 40 days);
        stk.classifyBallots(LATE, type(uint32).max);
        assertEq(_settleAllAndGap(0), 0, "after the windows end, I8 still holds with equality");
        uint256 gotL = _claim(LATE);
        uint256 gotP = _claim(PLAIN);
        assertTrue(gotL > 0 && gotP > 0, "non-degenerate: both received tokens");
        (uint128 injected, uint128 paidOut) = stk.xFlow(0);
        assertEq(gotL + gotP, uint256(paidOut), "the two claims account for all of paidOut");
        assertLe(uint256(paidOut), uint256(injected), "paid out does not exceed injected");
        assertEq(_settleAllAndGap(0), 0, "after claiming, I8 still holds with equality");
    }

    function acct2KeyTail(address u) internal view returns (uint32 t) {
        t = stk.xAcct2(u);
    }
}
