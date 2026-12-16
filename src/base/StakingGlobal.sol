// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {StakingBase, StakingCfg} from "./StakingBase.sol";
import {IStakeLedger} from "../interfaces/IStaking.sol";
import {ISovereignVoting} from "../interfaces/ISovereignVoting.sol";
import {GlobalRaw, AssetRaw, EntryRaw, ClipOp, PayOut} from "../interfaces/UnrigTypes.sol";
import {Windows} from "../lib/Windows.sol";
import {FixedPointMathLib} from "../lib/FixedPointMathLib.sol";
// FixedPointMathLib is an unmodified copy of Solady FixedPointMathLib v0.1.26
// (commit acd959aa4bd04720d640bf4e6a5c71037510cc4b).
import {PayoutLib} from "../lib/PayoutLib.sol";
import {ZeroAddress, RolesNotDistinct, DecimalsNot18, RewardExceedsCredited} from "../interfaces/UnrigErrors.sol";

/// @dev Local minimal interface: the token decimals() view, used by the constructor check.
interface IERC20Decimals {
    function decimals() external view returns (uint8);
}

/// @dev Local minimal interface: the token balanceOf() view.
interface IERC20 {
    function balanceOf(address a) external view returns (uint256);
}

/// @title StakingGlobal
/// @notice Global staking ledger: global state, release prefix sums, boundary processing, the boundary
/// functions, reward injection and raw getters.
/// @dev Compiled into Staking in the single-contract layout and into StakeLedger
/// in the split layouts.
abstract contract StakingGlobal is StakingBase, IStakeLedger {
    // ----- Global state (fixed slots) -----
    struct Cut {
        uint40 cutAt;
        uint128 D;
        uint32 pDone;
        uint32 lastFlag;
    }

    struct Pair {
        uint128 v0;
        uint128 v1;
    }

    struct Heads {
        uint32 nInj0;
        uint32 nInj1;
        uint32 nRec0;
        uint32 nRec1;
        // next-minter cache with capSet (Staking only); split layouts use StakingSplit.nextCap or StakeVote.nextCap,
        // and StakeLedger leaves both fields 0
        uint40 capEff;
        bool capSet;
    }

    struct Flow {
        uint128 injected;
        uint128 paidOut;
    }

    struct KeyC {
        uint96 C;
        uint96 lossR;
        uint8 started;
    }

    struct KeyB {
        uint96 addW;
        uint96 clipped;
    }

    /// Not named Entry: UnrigTypes.sol already defines Entry (used by the manifest)
    struct RelEntry {
        uint24 key;
        uint104 s0;
        uint128 s1;
    }

    /// The four outputs of `_accTo` (one value per asset each), packed in a struct to reduce stack depth
    struct Acc {
        uint256[2] A;
        uint256[2] R;
        uint256[2] orphan;
        uint256[2] carryN;
    }

    Cut internal cut;
    uint256[2] internal aCut;
    uint256[2] internal carry;
    Pair internal relCut;
    uint32[8] internal cursor; // index a * 4 + r * 2 + (0: iAct, 1: iFull); asset a, r = 0 inject / 1 recycle
    Heads internal heads;
    Flow[2] internal flow;

    mapping(uint256 => uint256) internal flagBits;
    mapping(uint32 => uint256[2]) internal aAt;
    mapping(uint32 => KeyC) internal keyC;
    mapping(uint32 => KeyB) internal keyB;
    mapping(uint256 => mapping(uint32 => RelEntry)) internal inj;
    mapping(uint256 => mapping(uint32 => RelEntry)) internal rec;

    address internal immutable ASSET0;
    address internal immutable ASSET1;
    address internal immutable CONVERTER_;

    /// @dev Reverts: ZeroAddress if c.asset0, c.asset1 or c.converter is the zero address; RolesNotDistinct
    /// unless c.asset0, c.asset1 and c.token are three different addresses; DecimalsNot18 if c.asset0 or c.asset1
    /// does not have 18 decimals.
    /// @param c The constructor arguments (see StakingCfg).
    constructor(StakingCfg memory c) {
        if (c.asset0 == address(0) || c.asset1 == address(0) || c.converter == address(0)) revert ZeroAddress();
        if (c.asset0 == c.asset1 || c.asset0 == c.token || c.asset1 == c.token) revert RolesNotDistinct();
        if (IERC20Decimals(c.asset0).decimals() != 18) revert DecimalsNot18(c.asset0);
        if (IERC20Decimals(c.asset1).decimals() != 18) revert DecimalsNot18(c.asset1);
        ASSET0 = c.asset0;
        ASSET1 = c.asset1;
        CONVERTER_ = c.converter;
    }

    /// @inheritdoc IStakeLedger
    function CONVERTER() external view override returns (address) {
        return CONVERTER_;
    }

    /// @inheritdoc IStakeLedger
    function ASSET(uint256 i) external view override returns (address) {
        return i == 0 ? ASSET0 : i == 1 ? ASSET1 : address(0);
    }

    // ----- Release prefix sums -----

    function _headOf(uint256 a, bool isRec) internal view returns (uint32) {
        Heads memory h = heads;
        return isRec ? (a == 0 ? h.nRec0 : h.nRec1) : (a == 0 ? h.nInj0 : h.nInj1);
    }

    function _entryOf(uint256 a, bool isRec, uint32 n) internal view returns (RelEntry memory) {
        return isRec ? rec[a][n] : inj[a][n];
    }

    /// @dev Advances linearly from the cursor to the index of the last entry with key <= limit - 1 (no entry qualifies
    /// when limit == 0)
    function _fwd(uint256 a, bool isRec, uint32 from, uint32 head, uint256 limit) internal view returns (uint32) {
        if (limit == 0) return from;
        uint256 target = limit - 1;
        while (from < head) {
            if (_entryOf(a, isRec, from + 1).key > target) break;
            unchecked {
                ++from;
            }
        }
        return from;
    }

    /// @dev Rounds down once, after aggregation
    function _rel(uint256 a, uint256 tau, uint32[8] memory cur) internal view returns (uint256) {
        uint256 pAct = _per(tau);
        uint256 pFull = tau > T30 ? _per(tau - T30) : 0;
        uint256 num;
        for (uint256 r = 0; r < 2; ++r) {
            bool isRec = r == 1;
            uint32 head = _headOf(a, isRec);
            uint256 b = a * 4 + r * 2;
            uint32 iAct = _fwd(a, isRec, cur[b], head, pAct);
            uint32 iFull = _fwd(a, isRec, cur[b + 1], head, pFull);
            cur[b] = iAct;
            cur[b + 1] = iFull;
            RelEntry memory eA = _entryOf(a, isRec, iAct);
            RelEntry memory eF = _entryOf(a, isRec, iFull);
            num += Windows.relNum(tau, U0, eA.s0, eA.s1, eF.s0, eF.s1);
        }
        return num / T30;
    }

    /// @dev Read-only
    function _accTo(uint256 tau, uint32[8] memory cur) internal view returns (Acc memory o) {
        uint256 d = cut.D;
        for (uint256 a = 0; a < 2; ++a) {
            uint256 rt = _rel(a, tau, cur);
            o.R[a] = rt;
            uint256 dR = rt - (a == 0 ? relCut.v0 : relCut.v1);
            if (d == 0) {
                o.A[a] = aCut[a];
                o.carryN[a] = carry[a];
                o.orphan[a] = dR; // released while nobody is staked
            } else {
                uint256 x = dR * P + carry[a];
                o.A[a] = aCut[a] + x / d; // rounds down
                o.carryN[a] = x % d;
            }
        }
    }

    // ----- Boundary processing -----

    function _step(uint32 k, uint32[8] memory cur) internal {
        Acc memory o = _accTo(_bnd(k), cur);
        aAt[k] = o.A;
        for (uint256 a = 0; a < 2; ++a) {
            if (o.orphan[a] != 0) _appendRec(a, k, o.orphan[a], 1, address(0));
        }
        uint128 dBefore = cut.D;
        uint256 dNew = dBefore;
        dNew = _stepEnd(k, o, dNew);
        dNew = _stepStart(k, dNew);
        emit BoundaryProcessed(k, o.A[0], o.A[1], dBefore, uint128(dNew));
        cut = Cut(uint40(_bnd(k)), uint128(dNew), k, cut.lastFlag);
        aCut = o.A;
        carry = o.carryN;
        relCut = Pair(uint128(o.R[0]), uint128(o.R[1]));
    }

    /// @dev The key whose window ends at boundary k
    function _stepEnd(uint32 k, Acc memory o, uint256 dNew) internal returns (uint256) {
        if (k < M + 1) return dNew;
        uint32 gE = uint32(k - 1 - M);
        KeyC memory kc = keyC[gE];
        if (kc.started == 0) return dNew;
        KeyB memory kb = keyB[gE];
        dNew -= 99 * uint256(kb.addW - kb.clipped);
        uint256 l = kc.lossR;
        if (l == 0) return dNew;
        uint256[2] memory aPrev = aAt[uint32(k - M)];
        for (uint256 a = 0; a < 2; ++a) {
            uint256 dA = o.A[a] - aPrev[a];
            uint256 r;
            if (dA <= ((o.R[a] + 1) * P - 1) / l) {
                // rounds down; compare before multiplying
                uint256 y = l * dA;
                r = y / P;
                o.carryN[a] += y % P;
            } else {
                r = o.R[a];
                emit AggClamped(gE, 1, a, dA, l); // defensive clamp
            }
            if (r > o.R[a]) r = o.R[a];
            if (r != 0) _appendRec(a, k, r, 0, address(0));
        }
        return dNew;
    }

    /// @dev The key whose window starts at boundary k
    function _stepStart(uint32 k, uint256 dNew) internal returns (uint256) {
        uint32 gS = k - 1;
        KeyC memory kc = keyC[gS];
        if (kc.C == 0) return dNew;
        (uint96 w, uint96 l) = ISovereignVoting(VOTING_).periodAgg(gS); // storage read only
        uint96 c = kc.C;
        uint96 addW = w < c ? w : c;
        uint96 rem = c - addW;
        uint96 lossR = l < rem ? l : rem;
        uint96 pre = keyB[gS].clipped;
        if (pre > addW) pre = addW;
        keyB[gS] = KeyB(addW, pre);
        keyC[gS] = KeyC(c, lossR, 1);
        dNew += 99 * uint256(addW - pre);
        if (w > c || l > rem) emit AggClamped(gS, 0, w, l, c); // clamps toward paying less; does not revert
        return dNew;
    }

    /// @dev Processes, in order, each flagBits bit k with cut.pDone < k <= min(per(nowTs), lastFlag)
    function _advance(uint40 nowTs, uint32 maxSteps, bool tail) internal returns (Acc memory o, uint32 remaining) {
        uint32[8] memory cur = cursor;
        uint256 pNow = _per(nowTs);
        uint32 lim = uint32(pNow < cut.lastFlag ? pNow : cut.lastFlag);
        uint32 k = cut.pDone;
        uint32 n;
        while (n < maxSteps) {
            uint32 nk = _nextFlag(k, lim);
            if (nk == 0) break;
            _step(nk, cur);
            k = nk;
            unchecked {
                ++n;
            }
        }
        remaining = _countFlags(k, lim);
        if (remaining == 0) {
            if (cut.pDone < pNow) cut.pDone = uint32(pNow); // move the scan start to now
            if (tail) o = _accTo(nowTs, cur);
        }
        cursor = cur;
    }

    function _nextFlag(uint32 from, uint32 lim) internal view returns (uint32) {
        uint256 s = uint256(from) + 1;
        while (s <= lim) {
            uint256 wi = s >> 8;
            uint256 w = flagBits[wi] >> (s & 255);
            if (w != 0) {
                uint256 t = s + FixedPointMathLib.log2(w & (~w + 1));
                return t <= lim ? uint32(t) : 0;
            }
            s = (wi + 1) << 8;
        }
        return 0;
    }

    function _countFlags(uint32 from, uint32 lim) internal view returns (uint32 c) {
        uint256 s = uint256(from) + 1;
        while (s <= lim) {
            uint256 wi = s >> 8;
            uint256 hi = ((wi + 1) << 8) - 1;
            if (hi > lim) hi = lim;
            uint256 w = flagBits[wi] >> (s & 255);
            uint256 span = hi - s + 1;
            if (span < 256) w &= (uint256(1) << span) - 1;
            while (w != 0) {
                w &= w - 1;
                unchecked {
                    ++c;
                }
            }
            s = hi + 1;
        }
    }

    function _writeCutG(uint40 nowTs, uint256 dNew, Acc memory o) internal {
        if (cut.D == 0) {
            for (uint256 a = 0; a < 2; ++a) {
                if (o.orphan[a] != 0) _appendRec(a, _per(nowTs), o.orphan[a], 1, address(0));
            }
        }
        cut = Cut(nowTs, uint128(dNew), cut.pDone, cut.lastFlag);
        aCut = o.A;
        carry = o.carryN;
        relCut = Pair(uint128(o.R[0]), uint128(o.R[1]));
    }

    /// @dev Clamps the same way as `inject`; keys are monotonic, so an entry is either merged into the last one or
    /// appended
    function _appendRec(uint256 a, uint256 key, uint256 r, uint8 kind, address from) internal {
        uint32 n = _headOf(a, true);
        RelEntry memory L = rec[a][n];
        bool merge = n != 0 && L.key >= key;
        uint256 kk = merge ? L.key : key;
        uint256 c1 = uint256(type(uint104).max) - L.s0;
        uint256 c2 = (uint256(type(uint128).max) - L.s1) / (kk + 1);
        if (r > c1) r = c1;
        if (r > c2) r = c2;
        if (r == 0) return;
        if (merge) {
            rec[a][n] = RelEntry(L.key, uint104(L.s0 + r), uint128(L.s1 + r * (kk + 1)));
        } else {
            rec[a][n + 1] = RelEntry(uint24(key), uint104(L.s0 + r), uint128(L.s1 + r * (key + 1)));
            _setRecHead(a, n + 1);
        }
        emit RewardRecycled(a == 0 ? ASSET0 : ASSET1, uint32(key), r, kind, from);
    }

    function _setRecHead(uint256 a, uint32 v) internal {
        if (a == 0) heads.nRec0 = v;
        else heads.nRec1 = v;
    }

    /// @dev Global part of the boost clip rebase; the personal ledger computes ops as (g, delta) in `_rebaseOps`
    function _applyClips(ClipOp[] memory ops) internal returns (int256 dD) {
        for (uint256 i = 0; i < ops.length; ++i) {
            uint32 g = ops[i].g;
            int128 d = ops[i].delta;
            KeyB memory kb = keyB[g];
            bool started = keyC[g].started != 0;
            if (d < 0) {
                uint256 mag = uint256(uint128(-d));
                if (started) {
                    uint256 room = kb.addW - kb.clipped;
                    uint256 dg = mag < room ? mag : room;
                    keyB[g].clipped = uint96(kb.clipped + dg);
                    dD -= int256(99 * dg);
                } else {
                    keyB[g].clipped = uint96(kb.clipped + mag); // deducted as min(clipped, addW) when the key starts
                }
            } else if (d > 0) {
                uint256 mag = uint256(uint128(d));
                uint256 dg = mag < kb.clipped ? mag : kb.clipped;
                keyB[g].clipped = uint96(kb.clipped - dg);
                if (started) dD += int256(99 * dg);
            }
        }
    }

    // ----- Boundary functions (internal in Staking; exposed as external functions by StakeLedger) -----

    function _syncG() internal returns (uint256[2] memory) {
        (Acc memory o,) = _advance(uint40(block.timestamp), type(uint32).max, true);
        return o.A;
    }

    function _aAtManyG(uint32[] memory ks) internal view returns (uint256[2][] memory out) {
        out = new uint256[2][](ks.length);
        for (uint256 i = 0; i < ks.length; ++i) {
            out[i] = aAt[ks[i]];
        }
    }

    function _writeCutB4(int256 dStake, ClipOp[] memory ops, uint256[2] memory flushAmt, address from) internal {
        uint40 nowTs = uint40(block.timestamp);
        uint256 g = _per(nowTs);
        for (uint256 a = 0; a < 2; ++a) {
            if (flushAmt[a] != 0) _appendRec(a, g, flushAmt[a], 2, from);
        }
        int256 dD = _applyClips(ops);
        uint32[8] memory cur = cursor;
        Acc memory o = _accTo(nowTs, cur);
        cursor = cur;
        int256 d = int256(uint256(cut.D)) + dStake + dD;
        _writeCutG(nowTs, uint256(d), o);
    }

    function _flushG(uint256[2] memory amt, address from) internal {
        uint256 g = _per(block.timestamp);
        for (uint256 a = 0; a < 2; ++a) {
            if (amt[a] != 0) _appendRec(a, g, amt[a], 2, from);
        }
    }

    function _escrowG(uint32 g, int256 dC, bool firstBallot) internal {
        if (firstBallot) {
            _setFlag(g + 1);
            uint32 e = uint32(g + 1 + M);
            _setFlag(e);
            if (cut.lastFlag < e) cut.lastFlag = e;
        }
        KeyC memory kc = keyC[g];
        keyC[g] = KeyC(dC >= 0 ? kc.C + uint96(uint256(dC)) : kc.C - uint96(uint256(-dC)), kc.lossR, kc.started);
    }

    function _setFlag(uint256 k) internal {
        flagBits[k >> 8] |= uint256(1) << (k & 255);
    }

    function _payRewardG(address to, uint256 a0, uint256 a1, PayOut memory out) internal {
        if (a0 != 0) {
            Flow memory f = flow[0];
            if (f.paidOut + a0 > f.injected) revert RewardExceedsCredited(0);
            flow[0] = Flow(f.injected, uint128(f.paidOut + a0));
        }
        if (a1 != 0) {
            Flow memory f = flow[1];
            if (f.paidOut + a1 > f.injected) revert RewardExceedsCredited(1);
            flow[1] = Flow(f.injected, uint128(f.paidOut + a1));
        }
        PayoutLib.pay(CONVERTER_, ASSET0, ASSET1, to, a0, a1, out); // native ETH last
    }

    // ----- inject (anyone; no lock, no advance; does not revert) -----

    /// @inheritdoc IStakeLedger
    function inject(address asset) external override returns (uint256 credited) {
        uint256 i;
        if (asset == ASSET0) {
            i = 0;
        } else if (asset == ASSET1) {
            i = 1;
        } else {
            emit InjectIgnored(asset); // compare first; no call is made to an unknown address
            return 0;
        }
        uint256 x;
        uint256 j;
        unchecked {
            // each step clamps to the remaining room; no wraparound, no revert
            Flow memory f = flow[i];
            uint256 held = f.injected > f.paidOut ? f.injected - f.paidOut : 0;
            uint256 bal = IERC20(asset).balanceOf(address(this));
            x = bal > held ? bal - held : 0;
            uint256 nowTs = block.timestamp;
            j = nowTs > U0 ? (nowTs - U0) / DELTA : 0;
            if (j > (1 << 24) - 2) j = (1 << 24) - 2;
            x = _injWrite(i, j, x, f);
        }
        if (x == 0) return 0;
        emit RewardInjected(asset, x, uint32(j));
        return x;
    }

    function _injWrite(uint256 i, uint256 j, uint256 x, Flow memory f) internal returns (uint256) {
        unchecked {
            Heads memory h = heads;
            uint32 n = i == 0 ? h.nInj0 : h.nInj1;
            RelEntry memory L = inj[i][n];
            bool merge = (n != 0 && L.key >= j) || n == type(uint32).max;
            uint256 kk = merge ? L.key : j;
            uint256 c1 = uint256(type(uint104).max) - L.s0;
            uint256 c2 = (uint256(type(uint128).max) - L.s1) / (kk + 1);
            uint256 c3 = uint256(type(uint128).max) - f.injected;
            if (x > c1) x = c1;
            if (x > c2) x = c2;
            if (x > c3) x = c3;
            if (x == 0) return 0;
            if (merge) {
                inj[i][n] = RelEntry(L.key, uint104(L.s0 + x), uint128(L.s1 + x * (kk + 1)));
            } else {
                inj[i][n + 1] = RelEntry(uint24(j), uint104(L.s0 + x), uint128(L.s1 + x * (j + 1)));
                if (i == 0) h.nInj0 = n + 1;
                else h.nInj1 = n + 1;
                heads = h;
            }
            flow[i] = Flow(uint128(f.injected + x), f.paidOut);
            return x;
        }
    }

    // ----- Raw getters (storage reads only, never revert) -----

    /// @inheritdoc IStakeLedger
    function pendingBoundaries() external view override returns (uint256) {
        uint256 pNow = _per(block.timestamp);
        uint32 lim = uint32(pNow < cut.lastFlag ? pNow : cut.lastFlag);
        return _countFlags(cut.pDone, lim);
    }

    /// @inheritdoc IStakeLedger
    function globalRaw() external view override returns (GlobalRaw memory) {
        Cut memory c = cut;
        return GlobalRaw(c.cutAt, c.D, c.pDone, c.lastFlag);
    }

    /// @inheritdoc IStakeLedger
    function assetRaw(uint256 i) external view override returns (AssetRaw memory r) {
        if (i >= 2) return r;
        Heads memory h = heads;
        r = AssetRaw({
            aCut: aCut[i],
            carry: carry[i],
            relCut: i == 0 ? relCut.v0 : relCut.v1,
            injected: flow[i].injected,
            paidOut: flow[i].paidOut,
            nInj: i == 0 ? h.nInj0 : h.nInj1,
            nRec: i == 0 ? h.nRec0 : h.nRec1,
            injIAct: cursor[i * 4],
            injIFull: cursor[i * 4 + 1],
            recIAct: cursor[i * 4 + 2],
            recIFull: cursor[i * 4 + 3]
        });
    }

    /// @inheritdoc IStakeLedger
    function entryRaw(uint256 i, bool isRec, uint32 n) external view override returns (EntryRaw memory) {
        if (i >= 2) return EntryRaw(0, 0, 0);
        RelEntry memory e = isRec ? rec[i][n] : inj[i][n];
        return EntryRaw(e.key, e.s0, e.s1);
    }
}
