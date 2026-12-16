// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Staking} from "../../src/Staking.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {RefIn, RefKey} from "./SettleOracle.sol";
import {IAdmin} from "../../src/interfaces/IAdmin.sol";

/// Test-only: exposes `_settle` and the internal state it needs, for a to-the-wei differential check against the
/// reference implementation (SettleOracle). Does not change a line of `src/`: the differential tests exactly
/// what is in `src/`.
contract StakingOracleHarness is Staking {
    constructor(StakingCfg memory c) Staking(c) {}

    // ───── Run the `_settle` under test directly and expose the state before and after ─────

    function xSync() external returns (uint256[2] memory) {
        return _b1Sync();
    }

    function xSettle(address u, uint256[2] memory aNow, uint40 nowTs) external returns (bool held) {
        return _settle(u, aNow, nowTs);
    }

    /// Tail write-out. `classifyBallots` / `claimReward` / `previewClaim` all call it, but each of those paths
    /// first runs `_b1Sync()`, syncing the accumulator to the real global state and overwriting whatever was set up
    /// here with `xSetAAt`. A targeted check of "no sEff write while held" can only call it directly.
    function xWindowsOver(address u, uint40 nowTs) external view returns (bool) {
        return _windowsOver(u, nowTs);
    }

    function xTailFlush(address u, uint40 nowTs, bool held) external {
        _tailFlush(u, nowTs, held);
    }

    function xScanStart(address u, uint256 t) external view returns (uint32) {
        return _scanStart(u, t);
    }

    // ───── Raw reads needed to build RefIn ─────

    function xAcct1(address u) external view returns (uint96 stake_, uint40 lastAt) {
        Acct1 memory a = acct1[u];
        return (a.stake, a.lastAt);
    }

    function xAcct2(address u) external view returns (uint32 keyTail) {
        return acct2[u].keyTail;
    }

    function xOwed(address u) external view returns (uint256, uint256) {
        return (owed[u][0], owed[u][1]);
    }

    function xPoolOwed(address u) external view returns (uint256, uint256) {
        return (poolOwed[u][0], poolOwed[u][1]);
    }

    function xAPaid(address u) external view returns (uint256, uint256) {
        return (aPaid[u][0], aPaid[u][1]);
    }

    function xAAt(uint32 k) external view returns (uint256, uint256) {
        return (aAt[k][0], aAt[k][1]);
    }

    function xKeyAt(address u, uint32 j) external view returns (uint32) {
        return keyList[u][j];
    }

    function xU0() external view returns (uint256) {
        return U0;
    }

    function xDelta() external view returns (uint256) {
        return DELTA;
    }

    function xM() external view returns (uint256) {
        return M;
    }

    /// Builds the reference implementation's input from the definition of K:
    /// from `_scanStart(u, t1)` up to `keyTail`, then filtered again by "the window intersects [t1, nowTs)".
    /// Whether the implementation under test filters correctly on its own is exactly what the differential checks.
    function xBuildIn(address u, uint40 nowTs, uint256[2] memory aNow) external view returns (RefIn memory x) {
        Acct1 memory a1 = acct1[u];
        Acct2 memory a2 = acct2[u];
        x.stake = a1.stake;
        x.lastAt = a1.lastAt;
        x.nowTs = nowTs;
        x.u0 = U0;
        x.delta = DELTA;
        x.m = M;
        x.aPaid0 = aPaid[u][0];
        x.aPaid1 = aPaid[u][1];
        x.aNow0 = aNow[0];
        x.aNow1 = aNow[1];
        x.owedIn0 = owed[u][0];
        x.owedIn1 = owed[u][1];
        x.poolIn0 = poolOwed[u][0];
        x.poolIn1 = poolOwed[u][1];

        uint32 j0 = _scanStart(u, a1.lastAt);
        uint32 n;
        for (uint32 j = j0; j < a2.keyTail; ++j) {
            if (_inK(u, j, a1.lastAt, nowTs)) ++n;
        }
        x.keys = new RefKey[](n);
        x.aB0 = new uint256[](uint256(n) * 2);
        x.aB1 = new uint256[](uint256(n) * 2);
        uint256 i;
        for (uint32 j = j0; j < a2.keyTail; ++j) {
            if (!_inK(u, j, a1.lastAt, nowTs)) continue;
            uint32 g = keyList[u][j];
            UKey1 memory k1 = uk1[u][g];
            UKey2 memory k2 = uk2[u][g];
            x.keys[i] = RefKey(g, k1.c, k2.X, k1.W, k2.ready);
            x.aB0[i * 2] = aAt[uint32(uint256(g) + 1)][0];
            x.aB1[i * 2] = aAt[uint32(uint256(g) + 1)][1];
            x.aB0[i * 2 + 1] = aAt[uint32(uint256(g) + 1 + M)][0];
            x.aB1[i * 2 + 1] = aAt[uint32(uint256(g) + 1 + M)][1];
            ++i;
        }
    }

    /// K = "…reached by the scan" ∧ "the window intersects [t1, nowTs)"
    function _inK(address u, uint32 j, uint256 t1, uint256 nowTs) internal view returns (bool) {
        uint32 g = keyList[u][j];
        return _bnd(uint256(g) + 1) < nowTs && _bnd(uint256(g) + 1 + M) > t1;
    }

    // ───── Writers for synthetic state (test-only; used to actually drive `_slow`) ─────
    // Scenarios driven through SovereignVoting almost always take the fast path (`_quota` keeps Σ commits within
    // stake, so `Hmax + Lmax ≤ S`). The slow path needs several keys with staggered windows, so these set the
    // state directly; the random timeline generator needs them too.
    function xSetAcct1(address u, uint96 stake_, uint40 lastAt) external {
        acct1[u] = Acct1(stake_, lastAt);
    }

    function xSetAcct2(address u, uint32 keyTail, uint32 unreadyHead) external {
        Acct2 memory a = acct2[u];
        acct2[u] = Acct2(keyTail, unreadyHead, a.nCkpt);
    }

    function xSetKey(address u, uint32 j, uint32 g, uint96 c, uint96 W, uint32 nB, uint32 nD, uint96 X, bool ready)
        external
    {
        keyList[u][j] = g;
        uk1[u][g] = UKey1(c, W, nB, nD);
        uk2[u][g] = UKey2(X, 0, ready);
    }

    function xSetAAt(uint32 k, uint256 v0, uint256 v1) external {
        aAt[k] = [v0, v1];
    }

    function xSetAPaid(address u, uint256 v0, uint256 v1) external {
        aPaid[u] = [v0, v1];
    }

    function xSetOwed(address u, uint256 v0, uint256 v1) external {
        owed[u] = [v0, v1];
    }

    function xSetPoolOwed(address u, uint256 v0, uint256 v1) external {
        poolOwed[u] = [v0, v1];
    }

    // ───── Checkpoint and lock views used by CheckpointAndPreview.t.sol and the quota tests ─────

    function xBalBefore(address u, uint256 p) external view returns (uint256) {
        return _balBefore(u, p);
    }

    function xCheckpoint(address u, uint40 nowTs, uint96 bal) external {
        _checkpoint(u, nowTs, bal);
    }

    function xCkptAt(address u, uint32 i) external view returns (uint40, uint96) {
        Ckpt memory c = ckpt[u][i];
        return (c.at, c.bal);
    }

    function xNCkpt(address u) external view returns (uint32) {
        return acct2[u].nCkpt;
    }

    function xLockedUpper(address u, uint40 nowTs) external view returns (uint256) {
        return _lockedUpper(u, nowTs);
    }

    // ───── Raw global-ledger reads used by the `cut.D` and key-bound invariant tests ─────
    // (`keyB` / `keyC` have no external getter)

    function xKeyB(uint32 g) external view returns (uint96 addW, uint96 clipped) {
        KeyB memory b = keyB[g];
        return (b.addW, b.clipped);
    }

    function xKeyC(uint32 g) external view returns (uint96 c, uint96 lossR, uint8 started) {
        KeyC memory c_ = keyC[g];
        return (c_.C, c_.lossR, c_.started);
    }

    function xCutD() external view returns (uint128) {
        return cut.D;
    }

    /// Boundary index processed so far. Whether a key's boost has been removed at its end must be judged from this,
    /// not from `per(nowTs)`: when time has passed a boundary that has not been processed yet, the boost is still
    /// in `cut.D`.
    function xPDone() external view returns (uint32) {
        return cut.pDone;
    }

    // ───── Raw fund-flow reads used by the fund-conservation invariant tests ─────

    /// Total of asset a released up to `nowTs` (prefix sum)
    function xRel(uint256 a) external view returns (uint256) {
        uint32[8] memory cur = cursor;
        return _rel(a, uint40(block.timestamp), cur);
    }

    /// Total of asset a scheduled in the release tables = s0 at the injection-table tail + s0 at the
    /// re-injection-table tail
    function xSchedTotal(uint256 a) external view returns (uint256) {
        Heads memory h = heads;
        uint32 nI = a == 0 ? h.nInj0 : h.nInj1;
        uint32 nR = a == 0 ? h.nRec0 : h.nRec1;
        return uint256(inj[a][nI].s0) + uint256(rec[a][nR].s0);
    }

    function xCarry(uint256 a) external view returns (uint256) {
        return carry[a];
    }

    /// Accumulator and remainder at the same point in time (`nowTs`) that `xSync` uses.
    /// The stored `carry` only runs to the previous boundary; the release after that boundary is already folded
    /// into the `A` used for settlement, so reconciling against the stored value would count that span twice.
    /// Precondition: `xSync` has been called (boundaries processed, cursor updated).
    function xAccNow() external view returns (uint256[2] memory A, uint256[2] memory carryN, uint256[2] memory orphan) {
        uint32[8] memory cur = cursor;
        Acc memory o = _accTo(uint40(block.timestamp), cur);
        return (o.A, o.carryN, o.orphan);
    }

    /// Raw fields of the user's ballot in this market. `ballotState` is only on the Lens side; Staking cannot read it.
    function xBallot(address u, uint256 mid) external view returns (uint96 amount, uint8 state, uint40 R) {
        PBallot memory b = pballot[u][mid];
        return (b.amount, b.state, b.R);
    }

    /// Allowance locked by unexpired commits (for the `lockedQ ≤ stake` invariant in StakingInvariants.t.sol)
    function xLockedQ(address u, uint40 nowTs) external view returns (uint256) {
        return _lockedQ(u, nowTs);
    }

    function xFlow(uint256 a) external view returns (uint128 injected, uint128 paidOut) {
        Flow memory f = flow[a];
        return (f.injected, f.paidOut);
    }
}
