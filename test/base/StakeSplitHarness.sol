// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakeLedger} from "../../src/split/StakeLedger.sol";
import {StakeFund} from "../../src/split/StakeFund.sol";
import {IAdmin} from "../../src/interfaces/IAdmin.sol";

/// Test-only: the `x`-prefixed backdoors of `StakingOracleHarness`, provided for the split layout
/// (the single-contract layout uses `StakingOracleHarness` itself). Does not change a line of `src/`.
///
/// Each contract exposes its own half:
///   the global ledger (`StakeLedger is StakingGlobal`) holds `cut` / `carry` / `aCut` / `inj` / `rec` /
///   `cursor` / `flow`, so `xAccNow` / `xRel` / `xSchedTotal` / `xCutD` / `xFlow` are on that side;
///   the personal ledger (`StakeFund is StakingPersonal`) holds `acct1` / `acct2` / `owed` / `poolOwed` /
///   `aPaid`, so those reads are on the other side.
///   The single-contract layout keeps both halves in one contract; which half reads what is exactly what the
///   split layout has to verify for itself.
///
/// Function bodies are identical to the same-named ones on `StakingOracleHarness`, so the two layouts' readings
/// cannot quietly diverge.
///
/// Three more views make all five legs of the exact equality checkable (see the `SameSecondCutShrinkSplit.t.sol`
/// header): `xRecTotal` (so `xSchedTotal` can be checked independently), `xKeyC` (an early key's `lossR` equals
/// the user's `coef`), `xUKey` (the user's `coef` and `W`, which decide whether `poolOwed` can be non-zero).

/// ───── Global ledger half ─────
contract StakeLedgerSplitHarness is StakeLedger {
    constructor(StakingCfg memory c) StakeLedger(c) {}

    /// Accumulator, remainder and orphan at the same point in time (`nowTs`) that `sync()` uses.
    /// The stored `carry` only runs to the previous boundary; the release after that boundary is already folded
    /// into the `A` used for settlement, so reconciling against the stored value would count that span twice.
    function xAccNow() external view returns (uint256[2] memory A, uint256[2] memory carryN, uint256[2] memory orphan) {
        uint32[8] memory cur = cursor;
        Acc memory o = _accTo(uint40(block.timestamp), cur);
        return (o.A, o.carryN, o.orphan);
    }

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

    function xCutD() external view returns (uint128) {
        return cut.D;
    }

    /// The stored remainder (only up to the previous boundary). `_accTo` divides it by the current `cut.D`.
    function xCarry(uint256 a) external view returns (uint256) {
        return carry[a];
    }

    function xFlow(uint256 a) external view returns (uint128 injected, uint128 paidOut) {
        Flow memory f = flow[a];
        return (f.injected, f.paidOut);
    }

    /// The re-injection part of the scheduled total (`xSchedTotal` = injection-table tail s0 + this).
    /// Exposed separately so `xSchedTotal` can be checked independently: comparing only the difference
    /// `sched − rel`, adding the same constant to both sides leaves it unchanged, and any implementation would pass
    /// either way.
    function xRecTotal(uint256 a) external view returns (uint256) {
        Heads memory h = heads;
        return uint256(rec[a][a == 0 ? h.nRec0 : h.nRec1].s0);
    }

    /// Global-ledger entry for key g (written by `_stepStart`). `lossR` is the zero-dividend share:
    /// at the window end `_stepEnd` re-injects `lossR·ΔA/P`; on the personal-ledger side it matches the span that
    /// `_dbSum` deducts.
    function xKeyC(uint32 g) external view returns (uint96 C, uint96 lossR, uint8 started) {
        KeyC memory k = keyC[g];
        return (k.C, k.lossR, k.started);
    }
}

/// ───── Personal ledger half ─────
///
/// Note that `StakeFund` moved all seven composite views to Lens, and `stakeOf` / `owedOf` / `poolOwedOf` on the
/// deployed contract always `revert MovedToLens()`. So in the split layout not even "how much has this user staked"
/// can be read, which is one reason this harness has to exist.
contract StakeFundSplitHarness is StakeFund {
    constructor(StakingCfg memory c, address vote_) StakeFund(c, vote_) {}

    function xAcct1(address u) external view returns (uint96 stake_, uint40 lastAt) {
        Acct1 memory a = acct1[u];
        return (a.stake, a.lastAt);
    }

    /// `stakeOf` on the deployed contract is `revert MovedToLens()`; this returns the same value from the raw slot
    function xStakeOf(address u) external view returns (uint256) {
        return acct1[u].stake;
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

    function xAcct2(address u) external view returns (uint32 keyTail) {
        return acct2[u].keyTail;
    }

    /// The user's four values on key g. `coef = c − X − (ready ? W : 0)` is exactly the zero-dividend share, and
    /// also the `Lc` in `cap = S − Lc` in `_segSplit`; whether `poolOwed` can be non-zero depends entirely on it.
    function xUKey(address u, uint32 g) external view returns (uint96 c, uint96 W, uint96 X, bool ready) {
        UKey1 memory k1 = uk1[u][g];
        UKey2 memory k2 = uk2[u][g];
        return (k1.c, k1.W, k2.X, k2.ready);
    }
}
