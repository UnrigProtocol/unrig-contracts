// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";
import {BoostKey} from "../../src/interfaces/UnrigTypes.sol";
import {ClassifyFirst, PreviewBoost} from "../../src/interfaces/UnrigErrors.sol";

/// Same-second settlement: the fast and slow paths must credit the zero-length span identically
///
/// ===== 1. Two mutations whose only effect is fast path → slow path =====
///
/// The key loop in `_settle` computes `Lmax` / `Hmax`, then picks the path by `Hmax + Lmax ≤ S`.
///   · `m.Lmax += _coef(u, g);` → `+= uk1[u][g].c`. For a key whose ballots all voted correctly,
///     `coef = c − X − W = 0` while `c = W > 0` ⇒ `Lmax` goes from 0 to W ⇒ the path test flips.
///   · `if (_bnd(g+1) >= nowTs || _bnd(g+1+M) <= m.t1) continue;` with the second clause removed
///     ⇒ keys whose window lies entirely before `t1` are also counted in `Lmax` ⇒ again fast path → slow path.
///
/// ===== 2. The fast and slow paths agree everywhere =====
///
/// For `t1 < nowTs` the two paths agree to the wei (telescoping sum). For `t1 == nowTs`, `_slow` treats the
/// zero-length span as the one segment [nowTs, nowTs], and `_inSeg` with x == y selects keys by
/// `sB < nowTs && nowTs < eB` (the same test as the key loop, `_fast` and `_dbSum`). When the fast-path condition
/// holds, this segment has H + Lc ≤ Hmax + Lmax ≤ S, so it neither stops nor caps: mm = Σmin(W,S), pp = 0,
/// identical to `_fast` to the wei.
/// The two fast → slow mutations above are therefore equivalent mutations, and this test would pass either way
/// against them. It is kept as a directed test that the same-second settlement is booked at the fast-path amount.
/// What it does catch is an implementation whose `_slow` skips the zero-length span (`_points` dedups
/// [t1, nowTs] to a single point, the segment loop never runs, `cr = pl = 0`), while `_fast` on the same input
/// has `t1 ≥ sB` ⇒ `lo = m.aP` and `nowTs < eB` ⇒ `hi = m.aS` ⇒ `cr += 99·w·(aS − aP)`: a difference of exactly
/// `99·min(W,S)·ΔA`.
/// The slow path's own accounting on the zero-length segment is pinned in closed form by the zero-span tests
/// below.
///
/// ===== 3. How that second arises =====
///
/// `_settle` returns early only if `lastAt == nowTs && aPaid == A(nowTs)`. `A` is not a function of time alone:
/// `_accTo` divides the stored `carry` by the current `cut.D` each time, so any write that lowers `D` makes `A`
/// jump forward by `⌊carry/dNew⌋` within the same second, with not a single wei released.
/// The state "this second is already settled, but `aPaid` sits before the jump" is therefore reachable. The
/// recipe follows `test_same_second_cutD_shrink_then_stake_does_not_mint_credit` in SameSecondCutShrink.t.sol:
/// leave a single staker → inject 999 wei and wait for it to release fully → anchor once → in the same second,
/// unstake to push `D` below `carry`.
///
/// ===== 4. Differential check =====
///
/// The reference implementation's early return matches `lastAt == nowTs && aPaid == aNow`, it handles the
/// zero-length span with the same point test, and `SettleFuzz` includes same-second inputs with `aPaid` behind.
/// The directed tests here still compute expected values by hand, not from the reference implementation.
contract SameSecondFastSlowTest is TestBase {
    AdminStub admin;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;

    address constant U = address(0xB0B);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;

    uint96 constant S0 = 1000e18; // starting stake: a single staker keeps the numbers simple
    uint96 constant CUT = 900e18; // amount unstaked in the same second; pushes D below carry
    uint96 constant W = 60e18; // W of the correctly voted key: the path test flips only if min(W,S') + W > S'
    uint96 constant C2 = 50e18; // expired losing key's committed amount: path test flips only if min(W,S') + C2 > S'

    uint256 U0;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        unrig = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0 = new ERC20Mock("DAI", "DAI", 18);
        a1 = new ERC20Mock("WETH", "WETH", 18);
        stk = new StakingOracleHarness(
            StakingCfg({
                voting: address(0xC0C0),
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
        unrig.transfer(U, uint256(S0) * 4);
        vm.prank(U);
        unrig.approve(address(stk), type(uint256).max);
        vm.prank(U);
        stk.stake(S0, 0);

        // Inject 999 wei into asset 1 and wait for it to release fully; `carry` builds up to 999e18 (= 999 × P)
        a1.mint(address(stk), 999);
        assertEq(stk.inject(address(a1)), 999, "precondition: all 999 wei credited");

        // Run past the 30-day release period, deliberately off a day boundary: `_fast` skips a key when
        // `sB >= nowTs`, so with nowTs on a boundary that key would be skipped and the test would be vacuous
        vm.warp(T0 + 40 * DELTA + 7 hours);
        stk.advance(type(uint32).max);
    }

    function _per(uint256 t) internal view returns (uint256) {
        return (t - U0) / DELTA;
    }

    /// Places two keys. The harness sets them directly so that the fast/slow choice is the only variable left:
    ///
    /// - Index 0: `g2 = per(nowTs) − M − 1`, a losing key (`W = 0`, `X = 0` ⇒ `coef = c2`).
    ///   Its window ended exactly at the start of this period: `bnd(g2+1+M) = bnd(per(nowTs)) ≤ t1`, while `_scanStart`
    ///   stops at `g + M + 2 ≤ per(t)` and `g2 + 32 = per + 1 > per` ⇒ it is scanned, but must be excluded by the
    ///   "window intersects [t1, nowTs)" test. Removing the second clause of that test targets this key.
    /// - Index 1: `g1 = per(nowTs) − 1`, a key whose ballots all voted correctly (`c = W`, `X = 0` ⇒ `coef = 0`);
    ///   its window contains nowTs. Accumulating `c` into `Lmax` targets this key (`Lmax` goes from `coef = 0`
    ///   to `c = W`).
    ///
    /// keyList must be in ascending `g` order: `_scanStart` walks backwards from the tail.
    ///
    /// Each mutation pushes `Hmax + Lmax` above `S`; the unmodified code stays within it:
    /// | | Lmax | Hmax + Lmax | vs S = 100e18+1 |
    /// |---|---|---|---|
    /// | unmodified | 0 (g2 excluded, g1's coef = 0) | 60e18 | ≤ ⇒ fast path |
    /// | second clause removed | 50e18 (g2 not excluded) | 110e18 | > ⇒ slow path |
    /// | `Lmax` accumulates `c` | 60e18 (g1 counted at c) | 120e18 | > ⇒ slow path |
    function _placeKeys() internal returns (uint32 g1, uint32 g2) {
        uint256 pt = _per(block.timestamp);
        g2 = uint32(pt - M - 1);
        g1 = uint32(pt - 1);
        stk.xSetKey(U, 0, g2, C2, 0, 1, 1, 0, true); // losing key: coef = c2
        stk.xSetKey(U, 1, g1, W, W, 1, 1, 0, true); // correctly voted key: coef = 0
        stk.xSetAcct2(U, 2, 0); // keyTail = 2

        assertTrue(g2 < g1, "precondition: keyList ascending by g (_scanStart walks back from the tail)");
        assertEq(
            U0 + (uint256(g2) + 1 + M) * DELTA,
            U0 + pt * DELTA,
            "precondition: g2's window end is exactly the start of the current period"
        );
        assertTrue(
            U0 + (uint256(g2) + 1 + M) * DELTA <= block.timestamp,
            unicode"precondition: g2's window has expired ⇒ it must be excluded"
        );
        assertTrue(
            uint256(g2) + M + 2 > pt,
            "precondition: g2 is still in _scanStart's scan range, so only the window test excludes it"
        );
        assertTrue(
            U0 + (uint256(g1) + 1) * DELTA < block.timestamp, "precondition: g1's window start is strictly before now"
        );
        assertTrue(U0 + (uint256(g1) + 1 + M) * DELTA > block.timestamp, "precondition: g1's window has not ended");
    }

    // ══════════════════════════════════════════════════════════════

    /// Premise test: the same-second state really is constructed. If this test fails, the next one is void.
    function test_premise_the_same_second_window_is_reachable() public {
        vm.prank(U);
        stk.stake(1, type(uint32).max); // anchor once: lastAt = now, aPaid = A(now)

        (, uint40 lastU0) = stk.xAcct1(U);
        assertEq(uint256(lastU0), block.timestamp, "precondition: this second is already marked as settled");

        _placeKeys();
        (uint256[2] memory aBefore,,) = stk.xAccNow();

        vm.prank(U);
        stk.unstake(CUT, type(uint32).max); // in the same second, push cut.D below carry

        (uint256[2] memory aAfter,,) = stk.xAccNow();
        (, uint256 ap1) = stk.xAPaid(U);
        (, uint40 lastU1) = stk.xAcct1(U);

        assertEq(uint256(lastU1), block.timestamp, "precondition: lastAt is still this second (t1 == nowTs)");
        assertTrue(
            aAfter[1] > aBefore[1], "precondition: A did jump forward within the same second (because cut.D shrank)"
        );
        assertTrue(ap1 < aAfter[1], "precondition: aPaid sits before the jump, so the early return does not fire");

        (uint96 st,) = stk.xAcct1(U);
        assertTrue(uint256(W) + W > uint256(st), unicode"precondition: min(W,S) + W > S ⇒ a mutation flips the path");
        assertTrue(uint256(W) <= uint256(st), unicode"precondition: min(W,S) + 0 ≤ S ⇒ fast path without mutation");
    }

    /// Pinning test: the same-second settlement must take the fast path and credit the boost share
    /// `99·min(W,S)·ΔA`.
    ///
    /// Expected value in closed form: `Δowed = (stake + 99·min(W, stake)) · ΔA`
    /// (the same formula as the fast-path control `_fastPathControl` in CrossLedger.t.sol).
    function test_same_second_settle_must_take_the_fast_path() public {
        vm.prank(U);
        stk.stake(1, type(uint32).max);
        _placeKeys();
        vm.prank(U);
        stk.unstake(CUT, type(uint32).max);

        (uint96 st,) = stk.xAcct1(U);
        (uint256 ob0, uint256 ob1) = stk.xOwed(U);
        (uint256 ap0, uint256 ap1) = stk.xAPaid(U);
        (uint256[2] memory aNow,,) = stk.xAccNow();
        uint256 k = aNow[1] - ap1;
        assertTrue(k > 0, "precondition: the jump is nonzero, otherwise the test is 0 == 0");
        assertEq(aNow[0], ap0, "precondition: asset 0 never injected; its side must not move (assets kept apart)");

        // Second settlement in the same second: t1 == nowTs and aPaid ≠ A(nowTs) ⇒ falls through to a normal
        // settlement
        stk.classifyBallots(U, 0);

        (uint256 oa0, uint256 oa1) = stk.xOwed(U);
        uint256 w = uint256(W) < uint256(st) ? uint256(W) : uint256(st);
        assertEq(oa1 - ob1, (uint256(st) + 99 * w) * k, unicode"pinned: fast-path amount (stake + 99·min(W,S))·ΔA");
        assertEq(oa0 - ob0, 0, "asset 0: not a single wei moved");
        assertTrue(99 * w * k > 0, "non-degenerate: the boost term is nonzero, distinguishable from a 1x-only credit");
    }

    // ══════════════════════════════════════════════════════════════
    // Slow path on the zero-length span
    //
    // Same base state as above: same second, aPaid behind by k. The slow-path setup uses two keys that both count:
    //   gL = per(now) − 2: losing key (W = 0, coef = C2 = 50e18);
    //   gW = per(now) − 1: correctly voted key (W = 60e18, coef = 0).
    //   S' = 100e18 + 1 ⇒ Hmax + Lmax = 60e18 + 50e18 > S' ⇒ slow path.
    //   Zero-length segment: Lc = 50e18, cap = S' − Lc = 50e18 + 1, mm = min(W, cap) = 50e18 + 1,
    //   pp = min(W, S') − mm = 10e18 − 1.
    //   Closed form: owed increase = (S' − Σcoef)·k + 99·mm·k, poolOwed increase = 99·pp·k.
    // An implementation whose slow path skips the zero-length span has cr = pl = 0: owed grows only by
    // (S' − Σcoef)·k and poolOwed does not move, so these tests fail.
    // ══════════════════════════════════════════════════════════════

    uint96 constant WU = 10e18; // committed amount of the key that is not ready

    /// After anchoring (lastAt = now, aPaid = A(now)) and unstaking CUT in the same second, returns
    /// k = A(now) − aPaid (asset 1)
    function _jump() internal view returns (uint256 k) {
        (uint256[2] memory aNow,,) = stk.xAccNow();
        (, uint256 ap1) = stk.xAPaid(U);
        (, uint40 lastAt) = stk.xAcct1(U);
        assertEq(uint256(lastAt), block.timestamp, "precondition: t1 == nowTs");
        k = aNow[1] - ap1;
        assertTrue(k > 0, "precondition: A jumped within the same second, aPaid is behind");
        (uint256 ap0,) = stk.xAPaid(U);
        assertEq(aNow[0], ap0, "precondition: asset 0 unchanged");
    }

    function _anchorAndCut() internal {
        _anchor();
        _cut();
    }

    /// Anchor once: lastAt = now, aPaid = A(now)
    function _anchor() internal {
        vm.prank(U);
        stk.stake(1, type(uint32).max);
    }

    /// Unstake in the same second, pushing cut.D below carry
    function _cut() internal {
        vm.prank(U);
        stk.unstake(CUT, type(uint32).max);
    }

    /// Expected values: count only the two keys inside the point test, gL (coef = C2) and gW (W)
    function _expect(uint256 st, uint256 k) internal pure returns (uint256 dOwed, uint256 dPool) {
        uint256 lc = C2;
        uint256 cap = st - lc;
        uint256 b = uint256(W) < st ? uint256(W) : st;
        uint256 mm = uint256(W) < cap ? uint256(W) : cap;
        uint256 pp = b - mm;
        dOwed = (st - lc) * k + 99 * mm * k;
        dPool = 99 * pp * k;
    }

    function _deltas(uint256 ob1, uint256 pb1) internal view returns (uint256 dOwed, uint256 dPool) {
        (, uint256 oa1) = stk.xOwed(U);
        (, uint256 pa1) = stk.xPoolOwed(U);
        return (oa1 - ob1, pa1 - pb1);
    }

    /// Regression: on the zero-length segment the slow path credits the boost (within the cap to owed, the
    /// excess over the cap to poolOwed)
    function test_slow_zero_span_credits_boost() public {
        uint256 pt = _per(block.timestamp);
        _anchor();
        stk.xSetKey(U, 0, uint32(pt - 2), C2, 0, 1, 1, 0, true); // gL losing
        stk.xSetKey(U, 1, uint32(pt - 1), W, W, 1, 1, 0, true); // gW correctly voted
        stk.xSetAcct2(U, 2, 0);
        _cut(); // keys already placed: unstake floor = coef = C2
        uint256 k = _jump();
        (uint96 st,) = stk.xAcct1(U);
        assertTrue(uint256(W) + C2 > uint256(st), unicode"precondition: Hmax + Lmax > S ⇒ slow path");
        assertTrue(uint256(W) > uint256(st) - C2, unicode"precondition: W > cap ⇒ excess over the cap, pp > 0");
        (, uint256 ob1) = stk.xOwed(U);
        (, uint256 pb1) = stk.xPoolOwed(U);

        stk.classifyBallots(U, 0);

        (uint256 dO, uint256 dP) = _deltas(ob1, pb1);
        (uint256 eO, uint256 eP) = _expect(st, k);
        assertEq(dO, eO, unicode"owed increase = (S − Σcoef)·k + 99·mm·k");
        assertEq(dP, eP, unicode"poolOwed increase = 99·pp·k");
        assertTrue(eP > 0, "non-degenerate: the excess share is nonzero");
        (uint256 ap0, uint256 ap1) = stk.xAPaid(U);
        (uint256[2] memory aNow,,) = stk.xAccNow();
        assertEq(ap1, aNow[1], "aPaid moved past the jump");
        assertEq(ap0, aNow[0], "asset 0 unchanged");
    }

    /// Fast vs slow on the same state, differing only by one losing key.
    /// Fast path (gW only): owed increase = (S + 99·min(W,S))·k.
    /// Slow path (gL + gW): owed increase + poolOwed increase + coef·k equals the fast path's owed increase. The
    /// total boost 99·min(W,S)·k is the same on both; the slow path only routes the excess over the cap to poolOwed
    /// and does not credit the losing key's coef·k.
    function test_fast_and_slow_agree_on_zero_span() public {
        uint256 pt = _per(block.timestamp);
        _anchorAndCut();
        uint256 k = _jump();
        (uint96 st,) = stk.xAcct1(U);
        (, uint256 ob1) = stk.xOwed(U);
        (, uint256 pb1) = stk.xPoolOwed(U);
        uint256 snap = vm.snapshotState();

        // fast path
        stk.xSetKey(U, 0, uint32(pt - 1), W, W, 1, 1, 0, true);
        stk.xSetAcct2(U, 1, 0);
        stk.classifyBallots(U, 0);
        (uint256 fO, uint256 fP) = _deltas(ob1, pb1);
        uint256 w = uint256(W) < uint256(st) ? uint256(W) : uint256(st);
        assertEq(fO, (uint256(st) + 99 * w) * k, unicode"fast path: (S + 99·min(W,S))·k");
        assertEq(fP, 0, "fast path credits nothing to the pool");

        // slow path
        vm.revertToState(snap);
        stk.xSetKey(U, 0, uint32(pt - 2), C2, 0, 1, 1, 0, true);
        stk.xSetKey(U, 1, uint32(pt - 1), W, W, 1, 1, 0, true);
        stk.xSetAcct2(U, 2, 0);
        stk.classifyBallots(U, 0);
        (uint256 sO, uint256 sP) = _deltas(ob1, pb1);
        assertTrue(sP > 0, "precondition: the slow path really capped (there is an excess)");
        assertEq(sO + sP + uint256(C2) * k, fO, unicode"slow owed + poolOwed + coef·k == fast owed");
    }

    /// Move to the next day boundary so that nowTs lands exactly on bnd(pt)
    function _toBoundary() internal returns (uint256 pt) {
        pt = _per(block.timestamp) + 1;
        vm.warp(U0 + pt * DELTA);
        stk.advance(type(uint32).max);
        assertEq(block.timestamp, U0 + pt * DELTA, "precondition: nowTs is exactly a boundary");
    }

    /// Boundary: a key with sB == nowTs does not count (no boost credited, no db deducted).
    /// gS = pt − 1: sB = bnd(pt) = nowTs; c = 70e18, W = 20e18, ready ⇒ coef = 50e18. A closed-interval test
    /// would count it.
    /// The keys are placed after the unstake (so gS's coef does not enter the unstake floor); settlement only looks
    /// at the keys present now.
    function test_boundary_key_starting_now_does_not_count() public {
        uint256 pt = _toBoundary();
        _anchorAndCut();
        uint256 k = _jump();
        stk.xSetKey(U, 0, uint32(pt - 3), C2, 0, 1, 1, 0, true); // gL
        stk.xSetKey(U, 1, uint32(pt - 2), W, W, 1, 1, 0, true); // gW
        stk.xSetKey(U, 2, uint32(pt - 1), 70e18, 20e18, 1, 1, 0, true); // gS: sB == nowTs
        stk.xSetAcct2(U, 3, 0);
        assertEq(U0 + pt * DELTA, block.timestamp, "precondition: gS's sB == nowTs");
        (uint96 st,) = stk.xAcct1(U);
        (, uint256 ob1) = stk.xOwed(U);
        (, uint256 pb1) = stk.xPoolOwed(U);

        stk.classifyBallots(U, 0);

        (uint256 dO, uint256 dP) = _deltas(ob1, pb1);
        (uint256 eO, uint256 eP) = _expect(st, k);
        assertEq(dO, eO, "a key with sB == nowTs earns no boost and has no db deducted");
        assertEq(dP, eP, "poolOwed is also computed from gL and gW only");
    }

    /// Boundary: a key with eB == nowTs does not count (no boost credited, no db deducted).
    /// gE = pt − 1 − M: eB = bnd(pt) = nowTs; c = 70e18, W = 20e18, ready ⇒ coef = 50e18. A closed-interval test
    /// would count it.
    function test_boundary_key_ending_now_does_not_count() public {
        uint256 pt = _toBoundary();
        _anchorAndCut();
        uint256 k = _jump();
        stk.xSetKey(U, 0, uint32(pt - 1 - M), 70e18, 20e18, 1, 1, 0, true); // gE: eB == nowTs
        stk.xSetKey(U, 1, uint32(pt - 3), C2, 0, 1, 1, 0, true); // gL
        stk.xSetKey(U, 2, uint32(pt - 2), W, W, 1, 1, 0, true); // gW
        stk.xSetAcct2(U, 3, 0);
        assertEq(U0 + (pt - 1 - M + 1 + M) * DELTA, block.timestamp, "precondition: gE's eB == nowTs");
        assertTrue(stk.xScanStart(U, block.timestamp) == 0, "precondition: gE is within the scan range");
        (uint96 st,) = stk.xAcct1(U);
        (, uint256 ob1) = stk.xOwed(U);
        (, uint256 pb1) = stk.xPoolOwed(U);

        stk.classifyBallots(U, 0);

        (uint256 dO, uint256 dP) = _deltas(ob1, pb1);
        (uint256 eO, uint256 eP) = _expect(st, k);
        assertEq(dO, eO, "a key with eB == nowTs earns no boost and has no db deducted");
        assertEq(dP, eP, "poolOwed is also computed from gL and gW only");
    }

    /// Stop: the zero-length segment has a key that is not ready and H + Lc > S ⇒ stop; `_settle` must return true
    /// (held).
    /// gU = pt − 3: not ready (nBallots = 1, nDone = 0), c = 10e18 ⇒ coef = 10e18.
    /// Lc = C2 + WU = 60e18, H = 60e18, H + Lc = 120e18 > S' = 100e18 + 1.
    /// The keys are placed after the unstake: during the unstake `_settleAndClassify` would classify gU's empty
    /// ballot (amount = 0) as FREE.
    function _placeHeld() internal returns (uint256 k) {
        uint256 pt = _per(block.timestamp);
        _anchorAndCut();
        k = _jump();
        stk.xSetKey(U, 0, uint32(pt - 3), WU, 0, 1, 0, 0, false); // gU not ready
        stk.xSetKey(U, 1, uint32(pt - 2), C2, 0, 1, 1, 0, true); // gL
        stk.xSetKey(U, 2, uint32(pt - 1), W, W, 1, 1, 0, true); // gW
        stk.xSetAcct2(U, 3, 0);
        (uint96 st,) = stk.xAcct1(U);
        assertTrue(uint256(W) + C2 + WU > uint256(st), unicode"precondition: H + Lc > S ⇒ stop");
    }

    /// `_settle` returns true and books nothing: the 1x share is not credited and aPaid does not move past the
    /// jump
    function test_zero_span_stop_returns_held() public {
        _placeHeld();
        uint256[6] memory before = _ledgerOf(U);
        uint256[2] memory A = stk.xSync();
        bool held = stk.xSettle(U, A, uint40(block.timestamp));
        assertTrue(held, "a stop on the zero-length segment must return held = true");
        uint256[6] memory afterS = _ledgerOf(U);
        assertEq(afterS[0], before[0], "owed0 unchanged");
        assertEq(afterS[1], before[1], "owed1 unchanged (the 1x share is also left for the next settlement)");
        assertEq(afterS[2], before[2], "poolOwed0 unchanged");
        assertEq(afterS[3], before[3], "poolOwed1 unchanged");
        assertEq(afterS[4], before[4], "aPaid0 unchanged");
        assertEq(afterS[5], before[5], "aPaid1 stays before the jump");
        (, uint40 lastAt) = stk.xAcct1(U);
        assertEq(uint256(lastAt), block.timestamp, "lastAt is still this second");
    }

    /// (owed0, owed1, poolOwed0, poolOwed1, aPaid0, aPaid1)
    function _ledgerOf(address u) internal view returns (uint256[6] memory r) {
        (r[0], r[1]) = stk.xOwed(u);
        (r[2], r[3]) = stk.xPoolOwed(u);
        (r[4], r[5]) = stk.xAPaid(u);
    }

    /// The stop is not a new way to get stuck: after stopping in the same second, settling in the next second
    /// without classifying still stops at t1 on the normal segment [t1, t1 + 1) (the same requirement, surfaced one
    /// second earlier by the same-second jump); after classifying, it clears within the same second.
    /// In this harness the "classify" step writes gU directly as ready (nDone = 1, W = 0, X = 0 ⇒ coef = WU), i.e.
    /// the key state after classifying a losing or withdrawn ballot. Why this matches real classification:
    /// `StakingPersonal._classifyApply` adds to owed in only two places, st == 4 (EXEMPT) and, when the key becomes
    /// ready, `k1.W > 0 && late`. LOSS (st == 3) and FREE (st == 5) change neither X nor W; they only increment nDone
    /// and set ready once all ballots are in. gU has only this one ballot and W = 0, so classifying it as LOSS or
    /// FREE adds nothing to owed, and the key state is exactly what is written here.
    /// The test that goes through the real classification entry point is in
    /// `test/audit/measure-twice-2026-12/SameSecondSlowSplit.t.sol` (production layout; SovereignVoting reports the
    /// ballot as unrevealed ⇒ LOSS); that test is the main evidence for this argument.
    /// After classifying, Lc = C2 + WU = 60e18, cap = S' − Lc, mm = min(W, cap), pp = min(W, S') − mm.
    /// Nothing new is released in the following second (the injection has fully released), so A does not move and
    /// the increase comes only from the jump k.
    function test_zero_span_stop_next_second_still_held_then_classify_clears() public {
        uint256 k = _placeHeld();
        uint256 t = block.timestamp;
        uint256[2] memory A = stk.xSync();
        assertTrue(stk.xSettle(U, A, uint40(t)), "precondition: stops in the same second");
        uint256[6] memory before = _ledgerOf(U);

        vm.warp(t + 1);
        A = stk.xSync();
        assertEq(A[1], before[5] + k, "precondition: A did not move again during this second");
        assertTrue(
            stk.xSettle(U, A, uint40(t + 1)), "next second, not classified: still held (normal segment stops at t1)"
        );
        (, uint40 lastAt) = stk.xAcct1(U);
        assertEq(uint256(lastAt), t, "the stop point is still t1");
        uint256[6] memory mid = _ledgerOf(U);
        assertEq(mid[1], before[1], "owed1 unchanged");
        assertEq(mid[3], before[3], "poolOwed1 unchanged");
        assertEq(mid[5], before[5], "aPaid1 unchanged");

        stk.xSetKey(U, 0, uint32(_per(t) - 3), WU, 0, 1, 1, 0, true); // gU classified: ready, coef = WU
        (, bool held) = stk.classifyBallots(U, 0);
        assertFalse(held, "after classifying, it clears within the same second");
        _assertCleared(before, k, A[1]);
    }

    /// After clearing: owed = (S − Σcoef)·k + 99·mm·k, poolOwed = 99·pp·k, Σcoef = C2 + WU
    function _assertCleared(uint256[6] memory before, uint256 k, uint256 aNow1) internal view {
        (uint96 st,) = stk.xAcct1(U);
        uint256 lc = uint256(C2) + WU;
        uint256 b = uint256(W) < uint256(st) ? uint256(W) : uint256(st);
        uint256 mm = uint256(W) < uint256(st) - lc ? uint256(W) : uint256(st) - lc;
        uint256[6] memory aft = _ledgerOf(U);
        assertEq(
            aft[1] - before[1], (uint256(st) - lc) * k + 99 * mm * k, unicode"owed = (S − Σcoef)·k + 99·mm·k"
        );
        assertEq(aft[3] - before[3], 99 * (b - mm) * k, unicode"poolOwed = 99·pp·k");
        assertEq(aft[5], aNow1, "aPaid moved past the jump");
    }

    function test_zero_span_stop_stake_classify_first() public {
        _placeHeld();
        vm.prank(U);
        vm.expectRevert(ClassifyFirst.selector);
        stk.stake(1, 0);
    }

    function test_zero_span_stop_unstake_classify_first() public {
        _placeHeld();
        vm.prank(U);
        vm.expectRevert(ClassifyFirst.selector);
        stk.unstake(1, 0);
    }

    function test_zero_span_stop_vote_classify_first() public {
        _placeHeld();
        vm.prank(address(0xC0C0)); // this harness's VOTING
        vm.expectRevert(ClassifyFirst.selector);
        stk.setVoteEscrow(U, 77, 1e18, uint40(block.timestamp + 36 hours), 0, 0);
    }

    /// Preview: on a stop, previewBoost reports held = true
    function test_zero_span_stop_previewBoost_reports_held() public {
        _placeHeld();
        try stk.previewBoost(U) {
            revert("previewBoost did not revert");
        } catch (bytes memory data) {
            bytes4 sel;
            assembly {
                sel := mload(add(data, 0x20))
            }
            assertTrue(sel == PreviewBoost.selector, "precondition: the revert data is PreviewBoost");
            bytes memory body = new bytes(data.length - 4);
            for (uint256 i = 0; i < body.length; ++i) {
                body[i] = data[i + 4];
            }
            (, bool held, uint40 stopAt,,,) = abi.decode(body, (BoostKey[], bool, uint40, uint256, uint256, uint256));
            assertTrue(held, "previewBoost reports held = true");
            assertEq(uint256(stopAt), block.timestamp, "the stop point is this second");
        }
    }
}
