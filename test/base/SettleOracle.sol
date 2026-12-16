// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

// =============================================================================================
// Reference implementation of `_settle` (for differential tests)
//
// Window functions are inlined (`per / bnd / lockEnd` are pure arithmetic). Rounding: the personal
// side does no division; the boost is always 99·x, unrounded.
//
// Style: recompute rather than factor out common subexpressions, and use extra locals rather than
// reuse memory. The goal is that every line can be checked by hand, not gas. Both assets
// (a ∈ {0,1}) are always laid out as `uint256[2]`; `S / Lc / H / coef / m / p / τs` do not depend
// on the asset and exist once.
//
// ---------------------------------------------------------------------------------------------
// Closed form (math first, then code). Let t1 = lastAt, t2 = nowTs, and A_a(t) the accumulator of
// asset a (×P):
//   A_a(t1) = aPaid_a, A_a(t2) = aNow_a, A_a(bnd(j)) = aAt[j] (given by the key's two slots in aB0/aB1).
// Window of key k: I_k = [sB_k, eB_k), sB_k = bnd(g_k+1), eB_k = bnd(g_k+1+M) = lockEnd(g_k).
//   coef_k = c_k − X_k − (ready_k ? W_k : 0)      amount that earns no dividend at all in this key's window
//   B_k    = min(W_k, S) (when ready_k ∧ W_k>0)    this key's uncapped boost base, S = stake
// Let the stop point be τs ∈ [t1, t2], aS_a = A_a(τs). This settlement writes:
//   owed_a += stake·[A_a(τs) − A_a(t1)]                    … (2)
//           + cr_a                                          … (3)
//           − db_a                                          … (4)
//   poolOwed_a += pl_a                                      … (5)
//   aPaid_a := aS_a; lastAt := τs; held := whether the slow path stopped (for t1 < t2 this is
//   τs < t2; when t1 == t2 and A jumped, the span is the single segment [t2, t2], and on a stop
//   τs == t2 while held is still true)
//   db_a = Σ_{k∈K} coef_k·[A_a(min(τs, eB_k)) − A_a(max(t1, sB_k))] (empty intervals skipped)
//
// The three accumulator quantities are kept separate:
//   `aPaid` = A(t1), read-only for the whole of `settleRef`; the left end of both (2) and (4).
//   `aL`    = left-end cursor of the slow path's sub-segment loop, local to `_slowPath`.
//   `aS`    = accumulator at the stop point; starts as A_now, falls back to `aL` on a stop, and is
//             written to `aPaid` last.
// In this file the three share no code path.
//
// ---------------------------------------------------------------------------------------------
// Preconditions of the reference implementation (input consistency; a violation reverts with a
// named error instead of silently returning a number):
//   `RefLastUAfterNow`      `lastAt ≤ nowTs`.
//   `RefBadWindowParams`    `delta ≥ 1`, `m ≥ 1` (`checkPeriod`; m = 30 on mainnet).
//   `RefBadABLength`        `aB0.length == aB1.length == 2·keys.length`.
//   `RefABInconsistent(j)`  The same boundary index j has different values in two keys' slots.
//                           `aAt[j]` is globally unique and written once, and the slow path's
//                           `aB[per(y)]` is also indexed by boundary index, so key g's e slot and
//                           key g+M's s slot must be equal.
//   `RefCoefUnderflow(i)`   `c_k < X_k + (ready?W_k:0)`: the subtraction in coef_k would underflow.
//   `RefI5Violated(Lc,S)`   `S − Lc` underflows in the slow path's m / p, i.e. invariant I5′
//                           ("every settled sub-segment has Lc ≤ S") is violated. Reported as a
//                           named error rather than lost among ordinary arithmetic panics.
//   `RefABMissing(j)`       A boundary index the slow path needs is not in any slot of K (the
//                           harness did not fill it as required).
// Not asserted (well-formedness is the harness's job): `Σcoef ≤ stake`, monotonic accumulators.
// Even when these are violated the formulas are still defined, and this contract computes them.
// =============================================================================================

struct RefKey {
    uint32 g; // key (period index)
    uint256 c; // uk1.c: this user's total committed amount for the key
    uint256 X; // uk2.X: classified exempt amount (EXEMPT) (escrow removal goes through uk1.c −= d, not X)
    uint256 W; // uk1.W: classified amount voted correctly
    bool ready; // uk2.ready: nDone == nBallots
}

struct RefIn {
    uint256 stake; // acct1.stake
    uint256 lastAt; // acct1.lastAt: settlement start t1
    uint256 nowTs;
    uint256 u0; // U0 of Windows
    uint256 delta; // period length Δ
    uint256 m; // M (30 on mainnet)
    RefKey[] keys; // in keyList order, already the run after scanStart
    uint256 aPaid0;
    uint256 aPaid1;
    uint256 aNow0;
    uint256 aNow1;
    // Two boundary values per key: aB[2*i] = aAt[g_i + 1], aB[2*i+1] = aAt[g_i + 1 + M]
    uint256[] aB0;
    uint256[] aB1;
    uint256 owedIn0;
    uint256 owedIn1;
    uint256 poolIn0;
    uint256 poolIn1;
}

struct RefOut {
    uint256 owed0;
    uint256 owed1;
    uint256 pool0;
    uint256 pool1;
    uint256 aPaidOut0;
    uint256 aPaidOut1;
    uint256 tauS; // new lastAt
    bool stopped; // stopped partway (explicit flag; on a stop in a zero-length segment tauS == nowTs)
}

contract SettleOracle {
    // WP Ch.5, "Rewards and Lock Penalties": the correctly voted portion gets 100x for 30 days
    // = the base 1x (already in the stake term) + an extra 99x.
    // Rounding: `99·x` is exact. Settlement does no division anywhere.
    uint256 internal constant BOOST = 99;

    error RefLastUAfterNow(uint256 lastAt, uint256 nowTs);
    error RefBadWindowParams(uint256 delta, uint256 m);
    error RefBadABLength(uint256 keys, uint256 len0, uint256 len1);
    error RefABInconsistent(uint256 boundary);
    error RefABMissing(uint256 boundary);
    error RefCoefUnderflow(uint256 i);
    error RefI5Violated(uint256 lc, uint256 s);

    // ==========================================================================================
    // 0. Windows (pure arithmetic, inlined)
    //    The division in `per` is the definition of a period, not a rounding point.
    // ==========================================================================================

    /// per(t) = t < u0 ? 0 : (t − u0)/delta
    function _per(uint256 t, uint256 u0, uint256 delta) internal pure returns (uint256) {
        return t < u0 ? 0 : (t - u0) / delta;
    }

    /// bnd(k) = u0 + k·delta
    function _bnd(uint256 k, uint256 u0, uint256 delta) internal pure returns (uint256) {
        return u0 + k * delta;
    }

    /// lockEnd(g) = bnd(g + 1 + m).
    function _lockEnd(uint256 g, uint256 u0, uint256 delta, uint256 m) internal pure returns (uint256) {
        return _bnd(g + 1 + m, u0, delta);
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    // ==========================================================================================
    // 1. Per-key quantities: all pure functions of (x, i), recomputed wherever they are used
    // ==========================================================================================

    /// Window start sB_k = bnd(g+1)
    function _sB(RefIn memory x, uint256 i) internal pure returns (uint256) {
        return _bnd(uint256(x.keys[i].g) + 1, x.u0, x.delta);
    }

    /// Window end eB_k = bnd(g+1+M) = lockEnd(g)
    function _eB(RefIn memory x, uint256 i) internal pure returns (uint256) {
        return _lockEnd(uint256(x.keys[i].g), x.u0, x.delta, x.m);
    }

    /// K = the keys reached by scanning back from keyTail under the "stop at the last settlement" rule
    /// whose window intersects [t1, nowTs).
    /// The caller does the first half (the scan stops at `g + M + 2 ≤ per(t1)`; the input keys are
    /// already the run after scanStart). This function does the second half:
    /// [sB, eB) ∩ [t1, nowTs) ≠ ∅ ⟺ sB < nowTs ∧ eB > t1.
    /// This check is load-bearing: the scan-stop condition `g+M+2 ≤ per(t1)` lets through a key with
    /// `g+1+M == per(t1)` whose window has already closed. On the fast path that key would get
    /// `a0 = aPaid > a1 = aAt[g+1+M]` and underflow (the zero-dividend deduction skips it explicitly,
    /// the fast path does not). A key with `sB ≥ nowTs`, whose window has not opened, would read a
    /// slot that was never requested (0) and overpay.
    function _inK(RefIn memory x, uint256 i) internal pure returns (bool) {
        return _sB(x, i) < x.nowTs && _eB(x, i) > x.lastAt;
    }

    /// coef_k = c_k − X_k − (ready_k ? W_k : 0).
    /// Until the key is ready, all of c − X is conservatively treated as voted incorrectly; once
    /// ready, W is taken out. That is why `_classify` credits 100x, not 99x, when the key becomes ready.
    function _coef(RefIn memory x, uint256 i) internal pure returns (uint256) {
        return x.keys[i].c - x.keys[i].X - (x.keys[i].ready ? x.keys[i].W : 0);
    }

    /// ready_g ∧ W_g > 0
    function _boosting(RefIn memory x, uint256 i) internal pure returns (bool) {
        return x.keys[i].ready && x.keys[i].W > 0;
    }

    /// min(W_g, S), S = stake
    function _minWS(RefIn memory x, uint256 i) internal pure returns (uint256) {
        if (!_boosting(x, i)) return 0;
        return _min(x.keys[i].W, x.stake);
    }

    /// act = {k : bnd(k+1) ≤ x ∧ y ≤ bnd(k+1+M)}
    /// Given that pts contains every window endpoint and is deduplicated, this closed-interval test is
    /// exactly equivalent to the half-open window [sB, eB) covering the whole segment. Without
    /// deduplication, a zero-length segment would put both the key whose window closes exactly at x and
    /// the key whose window opens exactly at x into act, overstating Lc.
    function _inAct(RefIn memory x, uint256 i, uint256 xx, uint256 yy) internal pure returns (bool) {
        if (!_inK(x, i)) return false;
        return _sB(x, i) <= xx && yy <= _eB(x, i);
    }

    // ==========================================================================================
    // 2. Reading `aB = B2(each key's g+1 and g+1+M in K that are ≤ per(nowTs))`
    //    aB[2i] = aAt[g_i+1], aB[2i+1] = aAt[g_i+1+M]; slots not requested are 0 (B2 returns 0 for
    //    a boundary never written).
    //    The fast-path d_g and the zero-dividend deduction always read the key's own slots by key index
    //    (the two helpers below) and never look up by boundary index: a linear reverse lookup by
    //    boundary index hits the other key's unfilled slot (0) when key g and key g+M share a boundary
    //    index, so the result depends on keyList order or underflows outright. The slow path's aR only
    //    has a boundary index and has to look it up; it uses `_aAtByBoundary`, and `_validate` ensures
    //    every slot with the same boundary index holds the same value, so the lookup does not depend on
    //    key order.
    // ==========================================================================================

    /// Boundary index of key i's slot `slot` (slot 0 = g+1, slot 1 = g+1+M)
    function _bIdx(RefIn memory x, uint256 i, uint256 slot) internal pure returns (uint256) {
        return uint256(x.keys[i].g) + 1 + (slot == 1 ? x.m : 0);
    }

    /// Value of key i's slot `slot` for asset a
    function _slot(RefIn memory x, uint256 i, uint256 slot, uint256 a) internal pure returns (uint256) {
        return a == 0 ? x.aB0[2 * i + slot] : x.aB1[2 * i + slot];
    }

    /// Left end of the zero-dividend deduction: a0 = (t1 ≥ sB) ? aPaid : aB[k+1], i.e. the accumulator
    /// at max(t1, sB). Uses the stored aPaid, not the slow-path cursor aL. The fast-path d_g uses the
    /// same left end.
    function _clipLeft(RefIn memory x, uint256 i, uint256 a) internal pure returns (uint256) {
        if (x.lastAt >= _sB(x, i)) return a == 0 ? x.aPaid0 : x.aPaid1;
        return _slot(x, i, 0, a);
    }

    /// Right end of the zero-dividend deduction: a1 = (τs < eB) ? aS : aB[k+1+M], i.e. the accumulator
    /// at min(τs, eB). The fast-path d_g right end is the same formula with τs → nowTs and aS → A_now.
    /// Both must share this one helper.
    function _clipRight(RefIn memory x, uint256 i, uint256 right, uint256 aSa, uint256 a)
        internal
        pure
        returns (uint256)
    {
        if (right < _eB(x, i)) return aSa;
        return _slot(x, i, 1, a);
    }

    /// For the slow path's aR: look up aAt[j] by boundary index j. Searches only the keys in K (slots
    /// are requested only for K). `_validate` ensures every slot for the same j holds the same value,
    /// so "first match wins" does not depend on key order.
    function _aAtByBoundary(RefIn memory x, uint256 j, uint256 a) internal pure returns (uint256) {
        for (uint256 i = 0; i < x.keys.length; i++) {
            if (!_inK(x, i)) continue;
            if (_bIdx(x, i, 0) == j) return _slot(x, i, 0, a);
            if (_bIdx(x, i, 1) == j) return _slot(x, i, 1, a);
        }
        revert RefABMissing(j);
    }

    // ==========================================================================================
    // 3. Input consistency (preconditions of the reference implementation; see the file header)
    // ==========================================================================================
    function _validate(RefIn memory x) internal pure {
        if (x.delta == 0 || x.m == 0) revert RefBadWindowParams(x.delta, x.m);
        if (x.lastAt > x.nowTs) revert RefLastUAfterNow(x.lastAt, x.nowTs);
        uint256 n = x.keys.length;
        if (x.aB0.length != 2 * n || x.aB1.length != 2 * n) {
            revert RefBadABLength(n, x.aB0.length, x.aB1.length);
        }
        uint256 pn = _per(x.nowTs, x.u0, x.delta);
        for (uint256 i = 0; i < n; i++) {
            if (!_inK(x, i)) continue;
            // The subtraction in coef_k does not underflow
            if (x.keys[i].c < x.keys[i].X + (x.keys[i].ready ? x.keys[i].W : 0)) {
                revert RefCoefUnderflow(i);
            }
            // Every slot with the same boundary index holds the same value (aAt[j] is written once and
            // globally unique). Only slots actually requested (boundary index ≤ per(nowTs)) are
            // compared; unrequested slots are always 0 and this file never reads them.
            for (uint256 si = 0; si < 2; si++) {
                uint256 b = _bIdx(x, i, si);
                if (b > pn) continue;
                for (uint256 j = i + 1; j < n; j++) {
                    if (!_inK(x, j)) continue;
                    for (uint256 sj = 0; sj < 2; sj++) {
                        if (_bIdx(x, j, sj) != b) continue;
                        if (_slot(x, i, si, 0) != _slot(x, j, sj, 0)) revert RefABInconsistent(b);
                        if (_slot(x, i, si, 1) != _slot(x, j, sj, 1)) revert RefABInconsistent(b);
                    }
                }
            }
        }
    }

    // ==========================================================================================
    // 4. Main body
    // ==========================================================================================

    /// `_settle(u, A_now, nowTs) → held`
    function settleRef(RefIn memory x) public pure returns (RefOut memory out) {
        _validate(x);

        // ---- t1 = lastAt. Default output = input unchanged (the early return writes no field).
        out.owed0 = x.owedIn0;
        out.owed1 = x.owedIn1;
        out.pool0 = x.poolIn0;
        out.pool1 = x.poolIn1;
        out.aPaidOut0 = x.aPaid0;
        out.aPaidOut1 = x.aPaid1;
        out.tauS = x.lastAt;
        out.stopped = false;

        // ---- if t1 == nowTs && aPaid == A_now: return false
        // Same early-return condition as the contract: if A jumped within the same second (aPaid ≠ A_now),
        // settle as usual; the span has zero length but the accumulator difference is real. An
        // implementation that only checks `lastAt == nowTs` here returns early in that second, and a
        // differential test against it never reaches that case.
        if (x.lastAt == x.nowTs && x.aPaid0 == x.aNow0 && x.aPaid1 == x.aNow1) {
            return out;
        }

        // ---- S = stake (constant over [t1, nowTs))
        // `_minWS`, `_fastPathCond` and `_segMP` all use x.stake.

        // ---- τs = nowTs; aS = A_now; cr = pl = 0
        // ---- (1) fast path / (2) slow path
        uint256 tauS;
        uint256[2] memory aS;
        uint256[2] memory cr;
        uint256[2] memory pl;
        bool stopped;
        (tauS, aS, cr, pl, stopped) = _crPl(x);

        // ======== (3) 1x principal and zero dividend: the right end is always τs ========

        // ---- 1x principal return: owed += stake·(aS − aPaid)
        // Uses stake (not sEff, not stake − Lc); the left end is again the stored aPaid.
        // Deductions are not made here; the zero-dividend deduction subtracts them exactly, per key and
        // per window.
        out.owed0 += x.stake * (aS[0] - x.aPaid0);
        out.owed1 += x.stake * (aS[1] - x.aPaid1);

        // ---- zero-dividend deduction
        uint256[2] memory db = _dbTotal(x, tauS, aS);

        // ---- owed += cr; owed −= db (checked); poolOwed += pl
        // Order: +cr first, then −db (the other order can underflow in between).
        out.owed0 += cr[0];
        out.owed1 += cr[1];
        out.owed0 -= db[0]; // checked: I5′ guarantees no underflow
        out.owed1 -= db[1];
        out.pool0 += pl[0];
        out.pool1 += pl[1];

        // ---- aPaid = aS; lastAt = τs (sEff is not written here; RefOut has no sEff)
        out.aPaidOut0 = aS[0];
        out.aPaidOut1 = aS[1];
        out.tauS = tauS;

        // ---- return stopped (explicit flag: on a stop in a zero-length segment τs == nowTs, so it
        // cannot be inferred from τs < nowTs)
        out.stopped = stopped;
    }

    // ==========================================================================================
    // 5. Path selection and cr / pl
    // ==========================================================================================
    function _crPl(RefIn memory x)
        internal
        pure
        returns (uint256 tauS, uint256[2] memory aS, uint256[2] memory cr, uint256[2] memory pl, bool stopped)
    {
        tauS = x.nowTs;
        aS = [x.aNow0, x.aNow1];
        cr = [uint256(0), uint256(0)];
        pl = [uint256(0), uint256(0)];

        if (_fastPathCond(x)) {
            cr = _fastCr(x); // (1) fast path: pl stays 0, never stops
        } else {
            (tauS, aS, cr, pl, stopped) = _slowPath(x); // (2) slow path
        }
    }

    // ==========================================================================================
    // 6. Lmax = Σ_{k∈K} coef_k; Hmax = max_{ready,W>0} min(W_g,S) (0 if none)
    //    Hmax is a max, not a Σ: the cap is min(W_g, S − Lc) for each key separately; two keys each
    //    get their own and do not share the headroom (WP Ch.5, "Rewards and Lock Penalties": boosts
    //    stack, each with its own 30-day countdown). Writing it as Σ only pushes inputs that belong on
    //    the fast path onto the slow path, and when the fast-path condition holds the two paths agree
    //    to the wei, so the difference is invisible in `_settle`'s output. It has to be pinned through
    //    `previewBoost`'s boost/clipped or a gas assertion; the differential test cannot catch it.
    // ==========================================================================================
    function _fastPathCond(RefIn memory x) internal pure returns (bool) {
        uint256 lmax = 0;
        uint256 hmax = 0; // "0 if none"
        for (uint256 i = 0; i < x.keys.length; i++) {
            if (!_inK(x, i)) continue;
            lmax += _coef(x, i);
            if (_boosting(x, i) && _minWS(x, i) > hmax) hmax = _minWS(x, i);
        }
        return hmax + lmax <= x.stake; // compared as a sum, no subtraction
    }

    // ==========================================================================================
    // 7. (1) Fast path: for g∈K, ready∧W>0: cr += 99·min(W_g,S)·d_g
    //    d_g = accumulator increase over window ∩ [t1, nowTs), endpoints taken with the same helpers as
    //    the zero-dividend deduction (τs→nowTs, aS→A_now).
    //    Fast-path condition holds ⇒ every sub-segment has B_k + Lc ≤ Hmax + Lmax ≤ S ⇒ no clipping
    //    (p ≡ 0) and no stop.
    // ==========================================================================================
    function _fastCr(RefIn memory x) internal pure returns (uint256[2] memory cr) {
        for (uint256 i = 0; i < x.keys.length; i++) {
            if (!_inK(x, i)) continue;
            if (!_boosting(x, i)) continue;
            cr[0] += BOOST * _minWS(x, i) * (_clipRight(x, i, x.nowTs, x.aNow0, 0) - _clipLeft(x, i, 0));
            cr[1] += BOOST * _minWS(x, i) * (_clipRight(x, i, x.nowTs, x.aNow1, 1) - _clipLeft(x, i, 1));
        }
    }

    // ==========================================================================================
    // 8. (2) Slow path
    // ==========================================================================================
    function _slowPath(RefIn memory x)
        internal
        pure
        returns (uint256 tauS, uint256[2] memory aS, uint256[2] memory cr, uint256[2] memory pl, bool stopped)
    {
        tauS = x.nowTs; // default
        aS = [x.aNow0, x.aNow1];

        // ---- pts and aL
        // Zero-length span (t1 == nowTs; reached only when A jumped within the same second): a single
        // segment [nowTs, nowTs]. On it `_inAct` applies `_inK` first (sB < nowTs ∧ eB > nowTs) and the
        // closed-interval half admits no further key. This is exactly the point test that the contract's
        // key loop, fast path and zero-dividend deduction reduce to when t1 == nowTs.
        uint256[] memory pts;
        if (x.lastAt == x.nowTs) {
            pts = new uint256[](2);
            pts[0] = x.nowTs;
            pts[1] = x.nowTs;
        } else {
            pts = _buildPts(x);
        }
        // aL is separate memory: it starts from aPaid (the first segment's left end is exactly t1) and
        // moves forward each segment; x.aPaid0/1 stay untouched until written back.
        uint256[2] memory aL = [x.aPaid0, x.aPaid1];

        for (uint256 s = 0; s + 1 < pts.length; s++) {
            // ---- aR = (y == nowTs) ? A_now : aB[per(y)]
            // y == nowTs must be checked first: when nowTs is not on a boundary, aAt[per(nowTs)] is the
            // value at a different time (or was never written, and B2 returns 0), and using it as aR
            // undercounts or overcounts the last segment.
            uint256[2] memory aR;
            if (pts[s + 1] == x.nowTs) {
                aR[0] = x.aNow0;
                aR[1] = x.aNow1;
            } else {
                // y must be some bnd(j) (everything in pts other than t1 and nowTs is a window
                // endpoint), and per(bnd(j)) = j
                aR[0] = _aAtByBoundary(x, _per(pts[s + 1], x.u0, x.delta), 0);
                aR[1] = _aAtByBoundary(x, _per(pts[s + 1], x.u0, x.delta), 1);
            }

            // ---- act / Lc / H
            uint256 lc = _segLc(x, pts[s], pts[s + 1]);
            uint256 h = _segH(x, pts[s], pts[s + 1]);

            // ---- if (∃k∈act: ¬ready_k) ∧ H + Lc > S: τs = x; aS = aL; break
            // Compared as a sum; nowhere in this function is `S − Lc` computed ahead of this check:
            // `Lc > S ∧ H == 0` must be judged a stop.
            if (_segHasUnready(x, pts[s], pts[s + 1]) && h + lc > x.stake) {
                tauS = pts[s]; // the stop point is this segment's left end
                aS[0] = aL[0]; // aS = aL (not aPaid, not A_now)
                aS[1] = aL[1];
                return (tauS, aS, cr, pl, true); // break: cr / pl from the sub-segments already settled are kept
            }

            // ---- m / p (only from here on is S − Lc safe)
            uint256 mAcc;
            uint256 pAcc;
            (mAcc, pAcc) = _segMP(x, pts[s], pts[s + 1], lc);

            // ---- sum first, then multiply: two multiplications per segment per asset; advance aL
            cr[0] += BOOST * mAcc * (aR[0] - aL[0]);
            pl[0] += BOOST * pAcc * (aR[0] - aL[0]);
            cr[1] += BOOST * mAcc * (aR[1] - aL[1]);
            pl[1] += BOOST * pAcc * (aR[1] - aL[1]);

            aL[0] = aR[0];
            aL[1] = aR[1];
        }
    }

    /// m = Σ_{act, ready∧W>0} min(W_g, S − Lc); p = Σ_{same} [min(W_g,S) − min(W_g, S−Lc)]
    /// Each key uses the headroom `S − Lc` in full; the keys do not split one share of it (boosts stack,
    /// WP Ch.5, "Rewards and Lock Penalties").
    /// Per segment, per ready key: `99·v·ΔA + 99·(B_k − v)·ΔA == 99·B_k·ΔA`.
    function _segMP(RefIn memory x, uint256 xx, uint256 yy, uint256 lc)
        internal
        pure
        returns (uint256 mAcc, uint256 pAcc)
    {
        // I5′: every settled sub-segment has Lc ≤ S. The stop condition requires `∃¬ready`, so the case
        // "all of act ready and Lc > S" is not caught by it and relies on the invariant alone. This
        // contract reports it as a named error.
        if (lc > x.stake) revert RefI5Violated(lc, x.stake);
        uint256 rem = x.stake - lc;
        for (uint256 i = 0; i < x.keys.length; i++) {
            if (!_inAct(x, i, xx, yy)) continue;
            if (!_boosting(x, i)) continue;
            uint256 v = _min(x.keys[i].W, rem);
            mAcc += v; // boost base actually in effect for this key
            pAcc += _minWS(x, i) - v; // the clipped part, non-negative
        }
    }

    /// Lc = Σ_act coef_k
    function _segLc(RefIn memory x, uint256 xx, uint256 yy) internal pure returns (uint256 lc) {
        for (uint256 i = 0; i < x.keys.length; i++) {
            if (!_inAct(x, i, xx, yy)) continue;
            lc += _coef(x, i);
        }
    }

    /// H = max_{act, ready, W>0} min(W_g, S) (0 if none). Max, not sum.
    /// Unlike Hmax in the fast-path condition, writing this per-segment H as Σ is observable.
    function _segH(RefIn memory x, uint256 xx, uint256 yy) internal pure returns (uint256 h) {
        for (uint256 i = 0; i < x.keys.length; i++) {
            if (!_inAct(x, i, xx, yy)) continue;
            if (!_boosting(x, i)) continue;
            if (_minWS(x, i) > h) h = _minWS(x, i);
        }
    }

    /// Stop precondition ∃k∈act: ¬ready_k (scans act only, not K: scanning K would stop too often)
    function _segHasUnready(RefIn memory x, uint256 xx, uint256 yy) internal pure returns (bool) {
        for (uint256 i = 0; i < x.keys.length; i++) {
            if (!_inAct(x, i, xx, yy)) continue;
            if (!x.keys[i].ready) return true;
        }
        return false;
    }

    // ==========================================================================================
    // 9. pts = sorted, deduplicated ({t1, nowTs} ∪ {bnd(k+1), bnd(k+1+M) : k∈K}) ∩ [t1, nowTs]
    //    Deduplication is for correctness, not gas: under act's closed-interval test a zero-length
    //    segment (x == y) also puts keys whose window closes exactly at x into act, overstating Lc
    //    and possibly causing a stop that should not happen.
    // ==========================================================================================
    function _buildPts(RefIn memory x) internal pure returns (uint256[] memory pts) {
        uint256 n = x.keys.length;
        uint256[] memory raw = new uint256[](2 + 2 * n);
        uint256 c = 0;

        raw[c] = x.lastAt;
        c++;
        raw[c] = x.nowTs;
        c++;
        for (uint256 i = 0; i < n; i++) {
            if (!_inK(x, i)) continue;
            // ∩ [t1, nowTs] is closed: points equal to an end are kept and merged by the dedup below
            if (_sB(x, i) >= x.lastAt && _sB(x, i) <= x.nowTs) {
                raw[c] = _sB(x, i);
                c++;
            }
            if (_eB(x, i) >= x.lastAt && _eB(x, i) <= x.nowTs) {
                raw[c] = _eB(x, i);
                c++;
            }
        }

        // Sort ascending (insertion sort, the plainest way; only a sorted, deduplicated result is
        // required, by any method)
        for (uint256 i = 1; i < c; i++) {
            uint256 v = raw[i];
            uint256 j = i;
            while (j > 0 && raw[j - 1] > v) {
                raw[j] = raw[j - 1];
                j--;
            }
            raw[j] = v;
        }

        // Deduplicate
        uint256[] memory tmp = new uint256[](c);
        uint256 d = 0;
        for (uint256 i = 0; i < c; i++) {
            if (i == 0 || raw[i] != raw[i - 1]) {
                tmp[d] = raw[i];
                d++;
            }
        }
        pts = new uint256[](d);
        for (uint256 i = 0; i < d; i++) {
            pts[i] = tmp[i];
        }
    }

    // ==========================================================================================
    // 10. Zero-dividend deduction db
    //     Takes back the overpaid 1x, per key by coef_k, over window ∩ [t1, τs]. coef_k is constant
    //     within the window, so each key is computed over its whole span; there is no need to split
    //     into segments as the boost does (the boost is split because clipping changes with Lc).
    // ==========================================================================================
    function _dbTotal(RefIn memory x, uint256 tauS, uint256[2] memory aS) internal pure returns (uint256[2] memory db) {
        for (uint256 i = 0; i < x.keys.length; i++) {
            if (!_inK(x, i)) continue;
            // Skip if sB ≥ τs or eB ≤ t1. The right side compares against τs, not nowTs: after a stop,
            // keys whose window starts in [τs, nowTs) are not touched this time.
            if (_sB(x, i) >= tauS) continue;
            if (_eB(x, i) <= x.lastAt) continue;
            db[0] += _coef(x, i) * (_clipRight(x, i, tauS, aS[0], 0) - _clipLeft(x, i, 0));
            db[1] += _coef(x, i) * (_clipRight(x, i, tauS, aS[1], 1) - _clipLeft(x, i, 1));
        }
    }
}
