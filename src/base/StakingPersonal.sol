// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {StakingBase, StakingCfg} from "./StakingBase.sol";
import {IStaking} from "../interfaces/IStaking.sol";
import {ISovereignVoting} from "../interfaces/ISovereignVoting.sol";
import {IUnrigToken} from "../interfaces/IUnrigToken.sol";
import {PayOut, PersonalRaw, KeyRaw, BallotRaw, BoostKey, ClipOp, minterEffective} from "../interfaces/UnrigTypes.sol";
import {Windows} from "../lib/Windows.sol";
import {
    ZeroAddress,
    DecimalsNot18,
    ZeroAmount,
    ClassifyFirst,
    InsufficientUnlocked,
    NothingToClaim,
    OnlyVoting,
    EscrowWindow,
    EscrowClosed,
    VoteQuotaExceeded,
    PreviewClaim,
    PreviewUnstake,
    PreviewQuota,
    PreviewBoost
} from "../interfaces/UnrigErrors.sol";

/// @dev Local minimal interface: the token decimals() view, used by the constructor check.
interface IERC20Decimals {
    function decimals() external view returns (uint8);
}

/// @dev Local minimal interface: the token transfer() and transferFrom() calls.
interface IERC20 {
    function transfer(address to, uint256 a) external returns (bool);
    function transferFrom(address from, address to, uint256 a) external returns (bool);
}

/// @title StakingPersonal
/// @notice Personal staking ledger: per-account storage, settlement, classification, entry points, previews and
/// getters.
/// @dev Compiled into Staking in the single-contract layout and into StakingSplit / StakeFund in the split layouts.
/// The boundary hooks (`_b*`) are abstract: Staking wires them to StakingGlobal's internal functions,
/// the split layouts to cross-contract calls to StakeLedger.
abstract contract StakingPersonal is StakingBase, IStaking {
    // ----- Per-account storage -----
    struct Acct1 {
        uint96 stake;
        uint40 lastAt;
    }

    struct Acct2 {
        uint32 keyTail;
        uint32 unreadyHead;
        uint32 nCkpt;
    }

    struct UKey1 {
        uint96 c;
        uint96 W;
        uint32 nBallots;
        uint32 nDone;
    }

    struct UKey2 {
        uint96 X;
        uint40 minPendingR;
        bool ready;
    }

    struct PBallot {
        uint96 amount;
        uint40 R;
        uint8 state;
    }

    /// Slot layout: `at` at bit 0 (40 bits), `bal` from bit 40 (96 bits). StakeVote reads checkpoints by raw slot;
    /// if this layout changes, StakeVote's decoding must change in the same edit.
    struct Ckpt {
        uint40 at;
        uint96 bal;
    }

    /// Working memory of `_settle` (reduces stack depth)
    struct SM {
        uint32 j0;
        uint32 tail;
        uint256 t1;
        uint256 S;
        uint256 Lmax;
        uint256 Hmax;
        uint256 tauS;
        uint256[2] aS;
        uint256[2] cr;
        uint256[2] pl;
        uint256[2] aL;
        uint256[2] aP;
        bool stopped;
    }

    mapping(address => Acct1) internal acct1;
    mapping(address => Acct2) internal acct2;
    mapping(address => uint256[2]) internal owed;
    mapping(address => uint256[2]) internal aPaid;
    mapping(address => uint256[2]) internal poolOwed;
    mapping(address => mapping(uint32 => uint32)) internal keyList;
    mapping(address => mapping(uint32 => UKey1)) internal uk1;
    mapping(address => mapping(uint32 => UKey2)) internal uk2;
    mapping(address => mapping(uint256 => PBallot)) internal pballot;
    mapping(address => mapping(uint32 => mapping(uint32 => uint256))) internal bucket;
    mapping(address => mapping(uint32 => Ckpt)) internal ckpt;

    address internal immutable TOKEN_;
    uint32 internal immutable MINTER_INDEX_;

    /// @dev Reverts: ZeroAddress if c.token is the zero address; DecimalsNot18 if c.token does not have 18
    /// decimals.
    /// @param c The constructor arguments (see StakingCfg).
    constructor(StakingCfg memory c) {
        if (c.token == address(0)) revert ZeroAddress();
        if (IERC20Decimals(c.token).decimals() != 18) revert DecimalsNot18(c.token);
        TOKEN_ = c.token;
        MINTER_INDEX_ = c.minterIndex;
    }

    function _applyCut(address u, int256 d, uint96 st, uint96 ns, uint40 nowTs) internal {
        _b4WriteCut(d, _rebaseOps(u, st, ns, nowTs), _poolAmt(u), u);
        acct1[u].stake = ns;
        _checkpoint(u, nowTs, ns);
    }

    function _settleFlush(address u, uint40 nowTs, uint32 n) internal returns (bool more, bool held) {
        uint256[2] memory A = _b1Sync();
        (more, held) = _settleAndClassify(u, A, nowTs, n, true);
        _tailFlush(u, nowTs, held);
    }

    function _flushPool(address u) internal {
        uint256[2] memory r = _poolAmt(u);
        if (r[0] != 0 || r[1] != 0) _b5Flush(r, u);
    }

    function _escrowMove(address voter, uint40 R, uint96 d, bool add, bool first) internal {
        uint32 g = uint32(_per(R));
        int256 dC = int256(uint256(d));
        if (add) {
            uk1[voter][g].c += d;
        } else {
            uk1[voter][g].c -= d;
            dC = -dC;
        }
        _b6Escrow(g, dC, first);
    }

    /// @inheritdoc IStaking
    function MINTER_INDEX() external view override returns (uint32) {
        return MINTER_INDEX_;
    }

    // ----- Boundary hooks (abstract) -----
    function _b1Sync() internal virtual returns (uint256[2] memory);
    function _b2AAtMany(uint32[] memory ks) internal view virtual returns (uint256[2][] memory);
    function _b4WriteCut(int256 dStake, ClipOp[] memory ops, uint256[2] memory flushAmt, address from) internal virtual;
    function _b5Flush(uint256[2] memory amt, address from) internal virtual;
    function _b6Escrow(uint32 g, int256 dC, bool firstBallot) internal virtual;
    function _b7PayReward(address to, uint256 a0, uint256 a1, PayOut memory out) internal virtual;
    /// @dev Next-minter cache: `heads.capEff` / `heads.capSet` in Staking, `nextCap` in StakingSplit. StakeFund
    /// keeps none (`_capRead` returns (false, 0)); in that layout StakeVote computes the allowance and keeps `nextCap`.
    function _capRead() internal view virtual returns (bool set, uint40 eff);
    function _capWrite(uint40 eff) internal virtual;

    // ----- Key scan -----

    /// @dev Returns the window start index: scans back from keyTail and stops at the first key with
    /// `g + M + 2 <= per(t)`.
    /// The `+2` margin and why it requires Delta >= 24 hours:
    ///
    /// The loop `break`s at the first key with `g + M + 2 <= per(t)`, which assumes
    /// keyList is ascending in g. keyList is appended in `_register` in first-registration order
    /// with `g = per(revealEndAt)` and is not sorted, so it is only approximately ascending.
    ///
    /// The disorder is bounded by `escrowWindow`, which requires `R in (now + 24h, now + 48h]`.
    /// If Y registers before X, then `R_Y <= t_Y + 48h` and `R_X > t_X + 24h >= t_Y + 24h`,
    /// so `R_Y - R_X < 24h`: the disorder is the number of period boundaries inside an interval shorter than 24h.
    /// With Delta >= 24h that is at most 1, so `g_Y <= g_X + 1`, and the break happens at
    /// `pt = g_X + M + 2 >= g_Y + M + 1 > g_Y + M`, when Y is already unlocked.
    ///
    /// Reverse constraint: with Delta below 24h the disorder can reach 2 periods, `+2` is not enough,
    /// and keys still under lock would be missed by the early stop.
    /// If Delta is set below 24 hours, this function must change in the same edit so that it scans fully
    /// under disorder (for example by not stopping at the first expired key, or by keeping keyList sorted).
    ///
    /// Delta is the constant `Windows.B24` (`DELTA = Windows.B24`); the full rationale and the reverse constraint
    /// are at the definition of `B24`.
    function _scanStart(address u, uint256 t) internal view returns (uint32 j) {
        j = acct2[u].keyTail;
        uint256 pt = _per(t);
        while (j > 0) {
            if (uint256(keyList[u][j - 1]) + M + 2 <= pt) break;
            unchecked {
                --j;
            }
        }
    }

    function _coef(address u, uint32 g) internal view returns (uint256) {
        UKey1 memory k1 = uk1[u][g];
        UKey2 memory k2 = uk2[u][g];
        return uint256(k1.c) - k2.X - (k2.ready ? k1.W : 0);
    }

    /// @dev Lists both boundary period indices (`g + 1` and `g + 1 + M`) of every key in [j0, tail); `_settle` reads
    /// their accumulator values with one `_b2AAtMany` call
    function _boundaries(address u, uint32 j0, uint32 tail) internal view returns (uint32[] memory ks) {
        ks = new uint32[](uint256(tail - j0) * 2);
        for (uint32 j = j0; j < tail; ++j) {
            uint32 g = keyList[u][j];
            uint256 i = uint256(j - j0) * 2;
            ks[i] = g + 1;
            ks[i + 1] = uint32(uint256(g) + 1 + M);
        }
    }

    function _lookup(uint32[] memory ks, uint256[2][] memory aB, uint256 k)
        internal
        pure
        returns (uint256[2] memory v)
    {
        for (uint256 i = 0; i < ks.length; ++i) {
            if (ks[i] == k) return aB[i];
        }
    }

    // ----- `_settle` -----

    function _settle(address u, uint256[2] memory aNow, uint40 nowTs) internal returns (bool) {
        Acct1 memory a1 = acct1[u];
        // The early return needs both `lastAt == nowTs` and `aPaid == A(nowTs)`: a write that lowers `cut.D` (unstake,
        // clipping in `_applyClips`, the 99x boost removal in `_stepEnd`) makes the next `StakingGlobal._accTo` advance
        // `A` within the same second with nothing released (the stored `carry` is divided by the current `cut.D`), and
        // that jump must be credited at the weight held when it happened. Returning on `lastAt` alone would leave
        // `aPaid` before the jump; a `stake()` in the same second would add weight back, and the next settlement would
        // credit the jump at the new stake, creating `Delta_stake * k / P` wei from nothing.
        // When the early return does not apply, settlement runs over the zero-length span at nowTs, where a key counts
        // iff `sB < nowTs && nowTs < eB` (what the key loop below, `_fast` and `_dbSum` reduce to when t1 == nowTs);
        // `_slow` treats the span as the one segment [nowTs, nowTs] under the same test, so the boost is credited (or
        // recycled) there too. If `_slow` stops there, nothing is credited and `_settle` reports held, hence the
        // explicit `stopped` flag rather than `tauS < nowTs`.
        if (a1.lastAt == nowTs && aPaid[u][0] == aNow[0] && aPaid[u][1] == aNow[1]) return false;
        SM memory m;
        m.t1 = a1.lastAt;
        m.S = a1.stake;
        m.tail = acct2[u].keyTail;
        m.j0 = _scanStart(u, m.t1);
        m.aP = aPaid[u];
        // Copy element by element: `m.aL = m.aP` is a memory-to-memory assignment that copies only the reference,
        // so `_slow`'s `m.aL[a] = aR[a]` would write through to `m.aP`, which `_dbSum` and `_tailAdd` later read
        // as the stored aPaid (the 1x principal term would become 0 on the slow path, and the zero-dividend
        // deduction could underflow). aL and aPaid are distinct quantities.
        m.aL[0] = m.aP[0];
        m.aL[1] = m.aP[1];
        m.tauS = nowTs;
        m.aS = aNow;

        uint32[] memory ks = _boundaries(u, m.j0, m.tail);
        uint256[2][] memory aB = _b2AAtMany(ks);

        for (uint32 j = m.j0; j < m.tail; ++j) {
            uint32 g = keyList[u][j];
            // Only scanned keys whose window intersects [t1, nowTs) count. `_scanStart` only decides where scanning
            // stops; keys whose window lies entirely before t1 must be skipped, otherwise Lmax is overstated (wrongly
            // pushing the fast path to the slow path) and `_fast` would get `hi < lo` and revert on the checked
            // subtraction, so every path through `_settle` would revert for the account.
            if (_bnd(uint256(g) + 1) >= nowTs || _bnd(uint256(g) + 1 + M) <= m.t1) continue;
            m.Lmax += _coef(u, g);
            UKey1 memory k1 = uk1[u][g];
            if (uk2[u][g].ready && k1.W > 0) {
                uint256 v = k1.W < m.S ? k1.W : m.S;
                if (v > m.Hmax) m.Hmax = v;
            }
        }

        if (m.Hmax + m.Lmax <= m.S) {
            _fast(u, m, aB, nowTs);
        } else {
            _slow(u, m, ks, aB, nowTs);
        }

        _tailAdd(u, m, aB);
        return m.stopped;
    }

    /// @dev (1) Fast path
    function _fast(address u, SM memory m, uint256[2][] memory aB, uint40 nowTs) internal view {
        for (uint32 j = m.j0; j < m.tail; ++j) {
            uint32 g = keyList[u][j];
            UKey1 memory k1 = uk1[u][g];
            if (!uk2[u][g].ready || k1.W == 0) continue;
            uint256 w = k1.W < m.S ? k1.W : m.S;
            uint256 i = uint256(j - m.j0) * 2;
            uint256 sB = _bnd(uint256(g) + 1);
            uint256 eB = _bnd(uint256(g) + 1 + M);
            // `d_g` = accumulator increase over window intersected with [t1, nowTs); zero when they do not intersect
            if (sB >= nowTs || eB <= m.t1) continue;
            for (uint256 a = 0; a < 2; ++a) {
                uint256 lo = m.t1 >= sB ? m.aP[a] : aB[i][a];
                uint256 hi = nowTs < eB ? m.aS[a] : aB[i + 1][a];
                m.cr[a] += 99 * w * (hi - lo);
            }
        }
    }

    /// Per-account aggregates over one sub-segment
    struct Seg {
        uint256 Lc;
        uint256 H;
        bool anyUnready;
        uint256 mm;
        uint256 pp;
    }

    /// @dev x < y: the window covers [x, y]. x == y only on the zero-length span (t1 == nowTs): the key counts iff
    /// `sB < x && x < eB`, the same test as the key loop in `_settle`, `_fast` and `_dbSum` there
    function _inSeg(uint32 g, uint256 x, uint256 y) internal view returns (bool) {
        uint256 sB = _bnd(uint256(g) + 1);
        uint256 eB = _bnd(uint256(g) + 1 + M);
        if (x == y) return sB < x && x < eB;
        return sB <= x && y <= eB;
    }

    function _segScan(address u, SM memory m, uint256 x, uint256 y) internal view returns (Seg memory sg) {
        for (uint32 j = m.j0; j < m.tail; ++j) {
            uint32 g = keyList[u][j];
            if (!_inSeg(g, x, y)) continue;
            sg.Lc += _coef(u, g);
            uint96 w = uk1[u][g].W;
            if (!uk2[u][g].ready) {
                sg.anyUnready = true;
            } else if (w > 0) {
                uint256 v = w < m.S ? w : m.S;
                if (v > sg.H) sg.H = v;
            }
        }
    }

    function _segSplit(address u, SM memory m, uint256 x, uint256 y, Seg memory sg) internal view {
        uint256 cap = m.S > sg.Lc ? m.S - sg.Lc : 0;
        for (uint32 j = m.j0; j < m.tail; ++j) {
            uint32 g = keyList[u][j];
            if (!_inSeg(g, x, y)) continue;
            uint96 w = uk1[u][g].W;
            if (!uk2[u][g].ready || w == 0) continue;
            uint256 v = w < cap ? w : cap;
            sg.mm += v;
            sg.pp += (w < m.S ? w : m.S) - v;
        }
    }

    /// @dev (2) Slow path: splits [t1, nowTs) into sub-segments at the account's key boundaries (<= 70 segments).
    /// A zero-length span (t1 == nowTs, reached only when A jumped within the second) is the one segment
    /// [nowTs, nowTs]; `_points` would give a single point and the loop would not run
    function _slow(address u, SM memory m, uint32[] memory ks, uint256[2][] memory aB, uint40 nowTs) internal view {
        uint256[] memory pts;
        if (m.t1 == nowTs) {
            pts = new uint256[](2);
            pts[0] = nowTs;
            pts[1] = nowTs;
        } else {
            pts = _points(u, m, nowTs);
        }
        for (uint256 s = 0; s + 1 < pts.length; ++s) {
            uint256 y = pts[s + 1];
            Seg memory sg = _segScan(u, m, pts[s], y);
            if (sg.anyUnready && sg.H + sg.Lc > m.S) {
                // stop here; compares `H + Lc > S` so that `S - Lc` (possibly negative) is never computed.
                // `stopped` is what `_settle` returns: on the zero-length span pts[s] == nowTs
                m.tauS = pts[s];
                m.aS = m.aL;
                m.stopped = true;
                return;
            }
            _segSplit(u, m, pts[s], y, sg);
            uint256[2] memory aR = y == nowTs ? m.aS : _lookup(ks, aB, _per(y));
            for (uint256 a = 0; a < 2; ++a) {
                // sum first, then multiply: two multiplications per segment per asset
                m.cr[a] += 99 * sg.mm * (aR[a] - m.aL[a]);
                m.pl[a] += 99 * sg.pp * (aR[a] - m.aL[a]);
                m.aL[a] = aR[a];
            }
        }
    }

    /// @dev sorted, deduplicated ({t1, nowTs} U {bnd(k+1), bnd(k+1+M)}) intersected with [t1, nowTs]
    function _points(address u, SM memory m, uint40 nowTs) internal view returns (uint256[] memory out) {
        uint256 n = uint256(m.tail - m.j0) * 2 + 2;
        uint256[] memory tmp = new uint256[](n);
        uint256 c;
        tmp[c++] = m.t1;
        tmp[c++] = nowTs;
        for (uint32 j = m.j0; j < m.tail; ++j) {
            uint32 g = keyList[u][j];
            uint256 s = _bnd(uint256(g) + 1);
            uint256 e = _bnd(uint256(g) + 1 + M);
            if (s > m.t1 && s < nowTs) tmp[c++] = s;
            if (e > m.t1 && e < nowTs) tmp[c++] = e;
        }
        // insertion sort + dedupe (<= 70 segments)
        for (uint256 i = 1; i < c; ++i) {
            uint256 v = tmp[i];
            uint256 k = i;
            while (k > 0 && tmp[k - 1] > v) {
                tmp[k] = tmp[k - 1];
                --k;
            }
            tmp[k] = v;
        }
        uint256 d;
        for (uint256 i = 0; i < c; ++i) {
            if (i == 0 || tmp[i] != tmp[i - 1]) tmp[d++] = tmp[i];
        }
        assembly {
            mstore(tmp, d)
        }
        out = tmp;
    }

    /// @dev Zero-dividend part: for each key, deducts coef times the accumulator increase over [t1, tauS)
    function _dbSum(address u, SM memory m, uint256[2][] memory aB) internal view returns (uint256[2] memory db) {
        for (uint32 j = m.j0; j < m.tail; ++j) {
            uint32 g = keyList[u][j];
            uint256 sB = _bnd(uint256(g) + 1);
            uint256 eB = _bnd(uint256(g) + 1 + M);
            if (sB >= m.tauS || eB <= m.t1) continue;
            uint256 i = uint256(j - m.j0) * 2;
            uint256 co = _coef(u, g);
            for (uint256 a = 0; a < 2; ++a) {
                uint256 a0 = m.t1 >= sB ? m.aP[a] : aB[i][a];
                uint256 a1v = m.tauS < eB ? m.aS[a] : aB[i + 1][a];
                db[a] += co * (a1v - a0);
            }
        }
    }

    /// @dev (3) 1x principal and zero-dividend parts, right end at tauS; then writes back
    function _tailAdd(address u, SM memory m, uint256[2][] memory aB) internal {
        Acct1 memory a1 = acct1[u];
        uint256[2] memory ow = owed[u];
        uint256[2] memory db = _dbSum(u, m, aB);
        uint256[2] memory po = poolOwed[u];
        for (uint256 a = 0; a < 2; ++a) {
            ow[a] += uint256(a1.stake) * (m.aS[a] - m.aP[a]);
            ow[a] += m.cr[a];
            ow[a] -= db[a]; // checked subtraction; relies on the accounting invariant
            po[a] += m.pl[a];
        }
        owed[u] = ow;
        poolOwed[u] = po;
        aPaid[u] = m.aS;
        acct1[u] = Acct1(a1.stake, uint40(m.tauS));
    }

    // ----- Classification -----

    /// @dev Reads SovereignVoting to determine the ballot's class; an unrevealed ballot is checked first
    function _voteState(address u, uint256 mid) internal view returns (uint8) {
        (, bool revealed, uint8 option) = ISovereignVoting(VOTING_).ballotOf(mid, u);
        if (!revealed) return 3; // LOSS
        (bool failed, uint8 winner) = ISovereignVoting(VOTING_).verdictOf(mid);
        if (failed) return 4; // EXEMPT
        return option == winner ? uint8(2) : uint8(3); // WIN / LOSS
    }

    /// @dev Preconditions: the account is settled (`_settle`); state == OPEN; R <= nowTs
    function _classify(address u, uint256 mid) internal {
        PBallot memory b = pballot[u][mid];
        uint32 g = uint32(_per(b.R));
        uint8 st = b.amount == 0 ? 5 : _voteState(u, mid); // FREE: a withdrawn ballot; SovereignVoting is not read
        b.state = st;
        pballot[u][mid] = b;
        _classifyApply(u, g, b.amount, st);
        emit BallotClassified(u, mid, st, b.amount);
    }

    function _classifyApply(address u, uint32 g, uint96 a, uint8 st) internal {
        uint256 t1 = acct1[u].lastAt;
        uint32[] memory ks = new uint32[](2);
        ks[0] = g + 1;
        ks[1] = uint32(uint256(g) + 1 + M);
        uint256[2][] memory aB = _b2AAtMany(ks);
        // catch up only to the settlement cursor
        uint256[2] memory aE = t1 >= _bnd(uint256(g) + 1 + M) ? aB[1] : aPaid[u];
        UKey1 memory k1 = uk1[u][g];
        UKey2 memory k2 = uk2[u][g];
        bool late = t1 > _bnd(uint256(g) + 1);
        if (st == 4) {
            k2.X += a;
            if (late) _addOwed(u, a, aE, aB[0]);
        } else if (st == 2) {
            k1.W += a;
        }
        k1.nDone += 1;
        if (k1.nDone == k1.nBallots) {
            k2.ready = true;
            // regardless of the last ballot's class
            if (k1.W > 0 && late) _addOwed(u, 100 * uint256(k1.W), aE, aB[0]);
        }
        uk1[u][g] = k1;
        uk2[u][g] = k2;
    }

    function _addOwed(address u, uint256 w, uint256[2] memory hi, uint256[2] memory lo) internal {
        uint256[2] memory ow = owed[u];
        ow[0] += w * (hi[0] - lo[0]);
        ow[1] += w * (hi[1] - lo[1]);
        owed[u] = ow;
    }

    /// @dev Swaps a matured ballot to the front of the unclassified region, then classifies it
    function _takeAndClassify(address u, uint32 g, uint32 i) internal {
        uint32 d = uk1[u][g].nDone;
        uint256 mid = bucket[u][g][i];
        if (i != d) {
            bucket[u][g][i] = bucket[u][g][d];
            bucket[u][g][d] = mid;
        }
        _classify(u, mid);
    }

    function _classifyMatured(address u, uint40 nowTs, uint32 budget) internal returns (bool) {
        Acct2 memory a2 = acct2[u];
        uint32 used;
        uint32 h = a2.unreadyHead;
        for (uint32 j = h; j < a2.keyTail; ++j) {
            uint32 g = keyList[u][j];
            if (_bnd(g) > nowTs || uk2[u][g].minPendingR > nowTs) continue; // skip keys not yet matured
            uint32 i = uk1[u][g].nDone;
            while (i < uk1[u][g].nBallots) {
                if (pballot[u][bucket[u][g][i]].R > nowTs) {
                    unchecked {
                        ++i;
                    }
                    continue;
                }
                if (used == budget) {
                    acct2[u].unreadyHead = h;
                    return true; // budget used up: one more candidate is only looked at to report that more remain
                }
                _takeAndClassify(u, g, i);
                unchecked {
                    ++used;
                }
                i = uk1[u][g].nDone;
            }
            if (uk2[u][g].ready && j == h) h = j + 1; // unreadyHead moves past fully classified keys
        }
        acct2[u].unreadyHead = h;
        return false;
    }

    function _settleAndClassify(address u, uint256[2] memory aNow, uint40 nowTs, uint32 budget, bool always)
        internal
        returns (bool more, bool held)
    {
        held = _settle(u, aNow, nowTs);
        if (held || always) more = _classifyMatured(u, nowTs, budget);
        if (held) held = _settle(u, aNow, nowTs); // resume from the stop point, at most once more
    }

    /// @dev Rounds down; the result is written out by `_b4WriteCut` or `_b5Flush`
    function _poolAmt(address u) internal returns (uint256[2] memory r) {
        uint256[2] memory po = poolOwed[u];
        for (uint256 a = 0; a < 2; ++a) {
            r[a] = po[a] / P;
            po[a] -= r[a] * P;
        }
        if (r[0] != 0 || r[1] != 0) poolOwed[u] = po;
    }

    function _windowsOver(address u, uint40 nowTs) internal view returns (bool) {
        uint32 tail = acct2[u].keyTail;
        for (uint32 j = _scanStart(u, nowTs); j < tail; ++j) {
            if (_bnd(uint256(keyList[u][j]) + 1 + M) > nowTs) return false;
        }
        return true;
    }

    function _lockedUpper(address u, uint40 nowTs) internal view returns (uint256 s) {
        uint32 tail = acct2[u].keyTail;
        for (uint32 j = _scanStart(u, nowTs); j < tail; ++j) {
            uint32 g = keyList[u][j];
            if (nowTs < _lockEnd(g)) s += _coef(u, g);
        }
    }

    /// @dev Used for the voting allowance
    function _lockedQ(address u, uint40 nowTs) internal view returns (uint256 s) {
        uint32 tail = acct2[u].keyTail;
        for (uint32 j = _scanStart(u, nowTs); j < tail; ++j) {
            uint32 g = keyList[u][j];
            if (nowTs < _lockEnd(g)) {
                UKey1 memory k1 = uk1[u][g];
                s += uint256(k1.c) - uk2[u][g].X - k1.W;
            }
        }
    }

    /// @dev Personal part of the boost clip rebase; the global part is `StakingGlobal._applyClips`
    function _rebaseOps(address u, uint256 sOld, uint256 sNew, uint40 nowTs) internal returns (ClipOp[] memory ops) {
        uint32 tail = acct2[u].keyTail;
        uint32 j0 = _scanStart(u, nowTs);
        ClipOp[] memory tmp = new ClipOp[](tail - j0);
        uint256 c;
        for (uint32 j = j0; j < tail; ++j) {
            uint32 g = keyList[u][j];
            UKey1 memory k1 = uk1[u][g];
            if (!uk2[u][g].ready || k1.W == 0 || nowTs >= _bnd(uint256(g) + 1 + M)) continue;
            uint256 a = k1.W < sNew ? k1.W : sNew;
            uint256 b = k1.W < sOld ? k1.W : sOld;
            if (a == b) continue;
            tmp[c++] = ClipOp(g, int128(int256(a) - int256(b)));
            emit BoostRebased(u, g, b, a);
        }
        assembly {
            mstore(tmp, c)
        }
        ops = tmp;
    }

    function _checkpoint(address u, uint40 nowTs, uint96 bal) internal {
        Acct2 memory a2 = acct2[u];
        uint32 n = a2.nCkpt;
        bool same = n > 0 && ckpt[u][n - 1].at == nowTs; // same second: overwrite the last entry
        ckpt[u][same ? n - 1 : n] = Ckpt(nowTs, bal);
        if (!same) acct2[u].nCkpt = n + 1;
    }

    /// @dev Binary search for the last checkpoint with `at < p` (strictly less: earlier rather than later).
    function _balBefore(address u, uint256 p) internal view returns (uint256) {
        uint32 lo;
        uint32 hi = acct2[u].nCkpt;
        while (lo < hi) {
            uint32 mid = (lo + hi) / 2;
            if (ckpt[u][mid].at < p) lo = mid + 1;
            else hi = mid;
        }
        return lo == 0 ? 0 : ckpt[u][lo - 1].bal;
    }

    // ----- Lookback cap from the next minter's effective time -----

    function _nextEffective() internal returns (bool has, uint40 effAt) {
        (bool set, uint40 cached) = _capRead();
        if (set) return (true, cached);
        (address minter, uint40 e) = IUnrigToken(TOKEN_).minterAt(uint256(MINTER_INDEX_) + 1);
        if (minter == address(0) || !minterEffective(e)) return (false, 0); // no cap until it is effective
        _capWrite(e); // an effective time never changes once reached
        return (true, e);
    }

    /// @dev Shared by execution and previewQuota
    function _quota(address voter, uint96 prev, uint40 nowTs, uint40 floorAt)
        internal
        returns (uint256 q, uint256 hist, uint256 used)
    {
        // 3 days before the commit, WP Ch.5, "Voting Eligibility and Allowance"
        hist = _balBefore(voter, Windows.lookback(nowTs));
        (bool has, uint40 effAt) = _nextEffective();
        if (has) {
            uint256 t = effAt > floorAt ? effAt : floorAt;
            uint256 h2 = _balBefore(voter, t);
            if (h2 < hist) hist = h2;
        }
        // `previewQuota` can be called for any (voter, mid). Once a ballot is classified as correct its amount is
        // in `W` and no longer counted in `_lockedQ` (which sums `c - X - W`), so `lq` can be below `prev`; the
        // subtraction saturates at 0. On the execution path `setVoteEscrow` rejects a classified ballot with
        // `EscrowClosed`, so `prev` there is 0 (first escrow) or the amount of an OPEN ballot.
        uint256 lq = _lockedQ(voter, nowTs);
        used = lq > prev ? lq - prev : 0; // add back this market's previous amount (saturating)
        uint256 lit = hist > used ? (hist - used) / 10 : 0; // rounds down
        uint256 st = acct1[voter].stake;
        uint256 phys = st > used ? st - used : 0;
        q = lit < phys ? lit : phys;
    }

    /// @dev Tail write-out: when not held and all windows have ended, poolOwed is written out as recycled rewards
    function _tailFlush(address u, uint40 nowTs, bool held) internal {
        if (held) return;
        if (_windowsOver(u, nowTs)) _flushPool(u);
    }

    // ----- Entry points (u = msg.sender) -----

    /// @inheritdoc IStaking
    function stake(uint96 amount, uint32 maxClassify) external override nonReentrant {
        address u = msg.sender;
        uint40 nowTs = uint40(block.timestamp);
        if (amount == 0) revert ZeroAmount();
        uint256[2] memory A = _b1Sync();
        (, bool held) = _settleAndClassify(u, A, nowTs, maxClassify, false); // classifies only when held
        if (held) revert ClassifyFirst();
        uint96 st = acct1[u].stake;
        uint96 ns = st + amount;
        _applyCut(u, int256(uint256(amount)), st, ns, nowTs);
        emit Staked(u, amount, ns);
        IERC20(TOKEN_).transferFrom(u, address(this), amount); // last step; the staked token has no callbacks
    }

    /// @inheritdoc IStaking
    function unstake(uint96 amount, uint32 maxClassify) external override nonReentrant {
        address u = msg.sender;
        uint40 nowTs = uint40(block.timestamp);
        if (amount == 0) revert ZeroAmount();
        uint256[2] memory A = _b1Sync();
        (, bool held) = _settleAndClassify(u, A, nowTs, maxClassify, true);
        if (held) revert ClassifyFirst();
        uint256 lk = _lockedUpper(u, nowTs);
        uint96 st = acct1[u].stake;
        uint256 free = st > lk ? st - lk : 0;
        if (amount > free) revert InsufficientUnlocked(amount, free, lk);
        uint96 ns = st - amount;
        _applyCut(u, -int256(uint256(amount)), st, ns, nowTs);
        emit Unstaked(u, amount, ns);
        IERC20(TOKEN_).transfer(u, amount);
    }

    /// @inheritdoc IStaking
    function claimReward(PayOut calldata out, uint32 maxClassify) external override nonReentrant {
        address u = msg.sender;
        uint40 nowTs = uint40(block.timestamp);
        _settleFlush(u, nowTs, maxClassify);
        uint256[2] memory ow = owed[u];
        uint256 p0 = ow[0] / P; // rounds down; while held, pays only up to the stop point
        uint256 p1 = ow[1] / P;
        if (p0 == 0 && p1 == 0) revert NothingToClaim();
        ow[0] -= p0 * P;
        ow[1] -= p1 * P;
        owed[u] = ow;
        emit RewardPaid(u, p0, p1);
        _b7PayReward(u, p0, p1, out); // paidOut is increased before the transfer; native ETH last
    }

    /// @inheritdoc IStaking
    function classifyBallots(address user, uint32 n) external override nonReentrant returns (bool more, bool held) {
        uint40 nowTs = uint40(block.timestamp);
        (more, held) = _settleFlush(user, nowTs, n);
    }

    /// Arguments of the increase branch (packed to reduce stack depth; internal only, the external signature is
    /// unchanged)
    struct EsArg {
        address voter;
        uint256 mid;
        uint96 amount;
        uint40 revealEndAt;
        uint40 floorAt;
        uint32 maxClassify;
        uint40 nowTs;
    }

    /// @dev Who may call `setVoteEscrow`. In Staking and StakingSplit it is SovereignVoting. In the three-contract
    /// layout SovereignVoting calls the vote ledger first, so StakeFund accepts the vote ledger, while `VOTING_` is
    /// still the real SovereignVoting (classification reads its `ballotOf` / `verdictOf`). The two roles must not be
    /// one address.
    function _onlyEscrowCaller() internal view virtual {
        if (msg.sender != VOTING_) revert OnlyVoting();
    }

    /// @inheritdoc IStaking
    function setVoteEscrow(
        address voter,
        uint256 mid,
        uint96 amount,
        uint40 revealEndAt,
        uint40 floorAt,
        uint32 maxClassify
    ) external override nonReentrant {
        _onlyEscrowCaller();
        PBallot memory b = pballot[voter][mid];
        if (b.state != 0 && b.state != 1) revert EscrowClosed();
        uint40 nowTs = uint40(block.timestamp);
        if (amount <= b.amount) {
            // Withdrawal, decrease or same-amount overwrite: constant steps, no advance, never reverts on allowance
            _escrowDownGate(b, nowTs);
            uint96 d = b.amount - amount;
            if (d > 0) _escrowMove(voter, b.R, d, false, false);
            pballot[voter][mid].amount = amount;
            emit VoteEscrowSet(voter, mid, amount);
            return; // the modifier still clears the lock after `_`
        }
        _escrowUp(EsArg(voter, mid, amount, revealEndAt, floorAt, maxClassify, nowTs));
    }

    // ----- Escrow gate hooks -----
    // Staking and StakingSplit use these as written. StakeFund overrides the two window gates as empty
    // (StakeVote checks the windows before calling) and replaces the allowance gate with a call to `StakeVote.quotaOf`.
    // The engine and accounting code is the same source in all layouts.

    /// @dev Window check of the decrease / withdrawal / same-amount branch
    function _escrowDownGate(PBallot memory b, uint40 nowTs) internal view virtual {
        if (!(b.state == 1 && uint256(nowTs) + H24 < b.R)) revert EscrowClosed();
    }

    /// @dev Window check of the increase branch (including the first escrow)
    function _escrowUpGate(PBallot memory b, EsArg memory g_) internal view virtual {
        if (b.state == 0) {
            if (!Windows.escrowWindow(g_.nowTs, g_.revealEndAt)) revert EscrowWindow();
        } else if (!(uint256(g_.nowTs) + H24 < b.R)) {
            revert EscrowClosed();
        }
    }

    /// @dev Allowance check (WP Ch.5, "Voting Eligibility and Allowance")
    function _escrowQuotaGate(EsArg memory g_, uint96 prevAmt) internal virtual {
        (uint256 q,,) = _quota(g_.voter, prevAmt, g_.nowTs, g_.floorAt);
        if (g_.amount > q) revert VoteQuotaExceeded(g_.amount, q);
    }

    function _escrowUp(EsArg memory g_) internal {
        PBallot memory b = pballot[g_.voter][g_.mid];
        _escrowUpGate(b, g_);
        {
            uint256[2] memory A = _b1Sync();
            (, bool held) = _settleAndClassify(g_.voter, A, g_.nowTs, g_.maxClassify, true);
            if (held) revert ClassifyFirst();
            _flushPool(g_.voter);
        }
        _escrowQuotaGate(g_, b.amount);
        bool first = b.state == 0;
        if (first) {
            b.R = g_.revealEndAt;
            b.state = 1; // OPEN
            _register(g_.voter, g_.mid, g_.revealEndAt);
        }
        _escrowMove(g_.voter, b.R, g_.amount - b.amount, true, first);
        b.amount = g_.amount;
        pballot[g_.voter][g_.mid] = b;
        emit VoteEscrowSet(g_.voter, g_.mid, g_.amount);
    }

    function _register(address voter, uint256 mid, uint40 revealEndAt) internal {
        uint32 g = uint32(_per(revealEndAt));
        UKey1 memory k1 = uk1[voter][g];
        UKey2 memory k2 = uk2[voter][g];
        if (k1.nBallots == 0) {
            uint32 tail = acct2[voter].keyTail;
            keyList[voter][tail] = g;
            acct2[voter].keyTail = tail + 1;
            k2.minPendingR = revealEndAt;
        } else if (k2.minPendingR != 0 && revealEndAt < k2.minPendingR) {
            k2.minPendingR = revealEndAt; // keep the earliest R registered under this key
        }
        bucket[voter][g][k1.nBallots] = mid;
        k1.nBallots += 1;
        uk1[voter][g] = k1;
        uk2[voter][g] = k2;
    }

    // ----- Previews (run the execution code, then revert with a result error; call via CALL only) -----

    /// @inheritdoc IStaking
    function previewClaim(address user, uint32 maxClassify) external virtual override nonReentrant {
        uint40 nowTs = uint40(block.timestamp);
        uint256[2] memory A = _b1Sync();
        (bool more, bool held) = _settleAndClassify(user, A, nowTs, maxClassify, true);
        _tailFlush(user, nowTs, held);
        uint256[2] memory ow = owed[user];
        revert PreviewClaim(ow[0] / P, ow[1] / P, more, held);
    }

    /// @inheritdoc IStaking
    function previewUnstake(address user, uint32 maxClassify) external virtual override nonReentrant {
        uint40 nowTs = uint40(block.timestamp);
        uint256[2] memory A = _b1Sync();
        (bool more, bool held) = _settleAndClassify(user, A, nowTs, maxClassify, true);
        uint256 lk = _lockedUpper(user, nowTs);
        uint256 st = acct1[user].stake;
        uint256 free = st > lk ? st - lk : 0;
        uint256 occupied;
        {
            uint32 tail = acct2[user].keyTail;
            uint256 pn = _per(nowTs);
            for (uint32 j = _scanStart(user, nowTs); j < tail; ++j) {
                uint32 g = keyList[user][j];
                if (g >= pn && nowTs < _lockEnd(g)) occupied += _coef(user, g);
            }
        }
        revert PreviewUnstake(st, free, lk, occupied, lk - occupied, more, held);
    }

    /// @inheritdoc IStaking
    function previewQuota(address voter, uint256 mid, uint40 floorAt, uint32 maxClassify)
        external
        virtual
        override
        nonReentrant
    {
        uint40 nowTs = uint40(block.timestamp);
        uint256[2] memory A = _b1Sync();
        (bool more, bool held) = _settleAndClassify(voter, A, nowTs, maxClassify, true);
        uint96 prev = pballot[voter][mid].amount;
        (uint256 q, uint256 hist, uint256 used) = _quota(voter, prev, nowTs, floorAt);
        revert PreviewQuota(q, hist, acct1[voter].stake, used, prev, more, held);
    }

    /// @inheritdoc IStaking
    function previewBoost(address user) external virtual override nonReentrant {
        uint40 nowTs = uint40(block.timestamp);
        uint256[2] memory A = _b1Sync();
        bool held = _settle(user, A, nowTs);
        (BoostKey[] memory keys, uint256 tw) = _boostKeys(user, nowTs);
        uint256[2] memory po = poolOwed[user];
        revert PreviewBoost(keys, held, acct1[user].lastAt, tw, po[0], po[1]);
    }

    /// @dev Lists, in key registration order, every fully classified key with correct votes whose window contains nowTs
    function _boostKeys(address user, uint40 nowTs) internal view returns (BoostKey[] memory keys, uint256 tw) {
        uint32 tail = acct2[user].keyTail;
        uint32 j0 = _scanStart(user, nowTs);
        keys = new BoostKey[](tail - j0);
        uint256 S = acct1[user].stake;
        uint256 lc;
        for (uint32 j = j0; j < tail; ++j) {
            uint32 g = keyList[user][j];
            if (_bnd(uint256(g) + 1) > nowTs || nowTs >= _bnd(uint256(g) + 1 + M)) continue;
            lc += _coef(user, g);
        }
        uint256 c;
        for (uint32 j = j0; j < tail; ++j) {
            BoostKey memory k = _boostOne(user, keyList[user][j], nowTs, S, lc);
            if (k.endAt == 0) continue;
            keys[c] = k;
            tw += k.boost;
            unchecked {
                ++c;
            }
        }
        assembly {
            mstore(keys, c)
        }
        // The 1x part is `stake - Lc` (the same quantity `_tailAdd` credits); `S = stake` only caps the boost.
        uint256 st = acct1[user].stake;
        tw += st > lc ? st - lc : 0; // display only; not used in any amount
    }

    function _boostOne(address user, uint32 g, uint40 nowTs, uint256 S, uint256 lc)
        internal
        view
        returns (BoostKey memory k)
    {
        uint256 sB = _bnd(uint256(g) + 1);
        uint256 eB = _bnd(uint256(g) + 1 + M);
        if (sB > nowTs || nowTs >= eB) return k;
        UKey1 memory k1 = uk1[user][g];
        if (!uk2[user][g].ready || k1.W == 0) return k;
        uint256 cap = S > lc ? S - lc : 0;
        uint256 b = 99 * (k1.W < cap ? k1.W : cap);
        k = BoostKey(g, k1.W, b, 99 * (k1.W < S ? k1.W : S) - b, uint40(sB), uint40(eB));
    }

    // ----- Personal views and raw getters (storage reads only, never revert) -----

    /// @inheritdoc IStaking
    function stakeOf(address user) external view virtual override returns (uint256) {
        return acct1[user].stake;
    }

    /// @inheritdoc IStaking
    function owedOf(address user) external view virtual override returns (uint256 owed0, uint256 owed1) {
        uint256[2] memory o = owed[user];
        return (o[0], o[1]);
    }

    /// @inheritdoc IStaking
    function poolOwedOf(address user) external view virtual override returns (uint256 owed0, uint256 owed1) {
        uint256[2] memory o = poolOwed[user];
        return (o[0], o[1]);
    }

    /// @inheritdoc IStaking
    function personalRaw(address user) external view virtual override returns (PersonalRaw memory) {
        Acct1 memory a1 = acct1[user];
        Acct2 memory a2 = acct2[user];
        return PersonalRaw(a1.stake, a1.lastAt, a2.keyTail, a2.unreadyHead, a2.nCkpt);
    }

    /// @inheritdoc IStaking
    function keyAt(address user, uint32 j) external view virtual override returns (KeyRaw memory r) {
        if (j >= acct2[user].keyTail) return r;
        uint32 g = keyList[user][j];
        UKey1 memory k1 = uk1[user][g];
        UKey2 memory k2 = uk2[user][g];
        return KeyRaw(g, k1.c, k1.W, k1.nBallots, k1.nDone, k2.X, k2.minPendingR, k2.ready);
    }

    /// @inheritdoc IStaking
    function bucketAt(address user, uint32 g, uint32 i) external view virtual override returns (uint256) {
        return bucket[user][g][i];
    }

    /// @inheritdoc IStaking
    function ballotRaw(address user, uint256 mid) external view virtual override returns (BallotRaw memory) {
        PBallot memory b = pballot[user][mid];
        return BallotRaw(b.amount, b.R, b.state);
    }
}
