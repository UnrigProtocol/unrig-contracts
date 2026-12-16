// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {ILensStake} from "../interfaces/ILens.sol";
import "../interfaces/LensTypes.sol";
import {PersonalRaw, KeyRaw, BallotRaw, AssetRaw, BoostKey} from "../interfaces/UnrigTypes.sol";
import {IMarkets} from "../interfaces/IMarkets.sol";
import {ISovereignVoting} from "../interfaces/ISovereignVoting.sol";
import {IStaking, IStakeLedger} from "../interfaces/IStaking.sol";
import {Windows} from "../lib/Windows.sol";
import {StakeRaw} from "../lib/StakeRaw.sol";
// Payloads of `settleAndRevert` / `boostSnapshot`, declared once in `UnrigErrors.sol`
import {SettleSnapshot, BoostSnapshot} from "../interfaces/UnrigErrors.sol";

/// @dev Local minimal interface: the StakeVote allowance query used by previewQuota.
interface IVoteAllowance {
    function quotaOf(address voter, uint256 mid, uint40 floorAt) external returns (uint256);
}

struct SettleSnap {
    uint96 stake;
    uint40 lastAt;
    uint256 owed0;
    uint256 owed1;
    uint256 pool0;
    uint256 pool1;
    uint32 keyTail;
    uint32 unreadyHead;
    uint32 nCkpt;
    bool more;
    bool held;
}
import "../interfaces/UnrigErrors.sol";

/// @title LensStake
/// @notice Split layout: LensStake (manifest name lens.stake).
/// @dev Function set = ILensStake, the same as in the unsplit Lens. The preview functions
/// (`previewClaimReward`, `previewUnstake`, `previewQuota`, `previewBoost`) are not `view`:
/// they make state-changing CALLs.
/// In the three-contract staking layout (StakeFund, StakeVote, StakeLedger), `StakeFund`'s composite
/// read-only functions revert with `MovedToLens()`; this contract decodes the raw slots through `StakeRaw`
/// instead. Tied to the `StakingPersonal` storage layout: a slot change there must update `StakeRaw` in the
/// same edit.
/// @custom:security-contact security@unrig.io
contract LensStake is ILensStake {
    // ----- Wiring, fixed at construction (public getters of the same name; not part of the ILens interface) -----
    address public immutable MARKETS;
    address public immutable VOTING;
    address public immutable STAKING;
    address public immutable STAKE_LEDGER;
    address public immutable VOTE;
    // DELTA (the staking period length Delta, 24 hours) is `Windows.B24` and M (m, the number of
    // staking periods in 30 days) is `Windows.PERIODS`: the same library constants Staking uses.
    // ORIGIN (u0) is read from Staking at construction.
    uint256 internal constant DELTA = Windows.B24;
    uint256 internal constant M = Windows.PERIODS;

    uint256 public immutable ORIGIN;

    /// @dev Cross-checks the wiring (Staking.VOTING) and reverts without error data on a mismatch or a zero
    /// `vote_`; reads ORIGIN from Staking. Emits no events.
    /// @param markets_ This version's Markets.
    /// @param voting_ This version's Community Sovereign Voting.
    /// @param staking_ This version's staking contract (StakeFund in the split layout).
    /// @param stakeLedger_ This version's StakeLedger.
    /// @param vote_ This version's StakeVote.
    constructor(address markets_, address voting_, address staking_, address stakeLedger_, address vote_) {
        if (IStaking(staking_).VOTING() != voting_) revert();
        if (vote_ == address(0)) revert();
        MARKETS = markets_;
        VOTING = voting_;
        STAKING = staking_;
        STAKE_LEDGER = stakeLedger_;
        VOTE = vote_;
        ORIGIN = IStaking(staking_).ORIGIN();
    }

    function _bounds(uint256 from, uint256 count, uint256 total) internal pure returns (uint256 end, uint256 next) {
        if (from >= total) return (from, 0);
        if (count == 0) return (from, from);
        end = count > total - from ? total : from + count;
        next = end < total ? end : 0;
    }

    /// @inheritdoc ILensStake
    function stakingParams() external view returns (StakingParams memory p) {
        p.staking = STAKING;
        p.stakeLedger = STAKE_LEDGER;
        p.voting = VOTING;
        p.token = IStaking(STAKING).TOKEN();
        p.asset0 = IStakeLedger(STAKE_LEDGER).ASSET(0);
        p.asset1 = IStakeLedger(STAKE_LEDGER).ASSET(1);
        p.converter = IStakeLedger(STAKE_LEDGER).CONVERTER();
        p.origin = ORIGIN;
        p.minterIndex = IStaking(STAKING).MINTER_INDEX();
    }

    /// @inheritdoc ILensStake
    function stakeOf(address user) external view returns (uint256) {
        return StakeRaw.stakeOf(STAKING, user);
    }

    // ----- Previews (assembled by this contract) -----
    //
    // StakeFund keeps a single `settleAndRevert(user, maxClassify)`: it runs
    // `_b1Sync` + `_settleAndClassify` + `_tailFlush`, then reverts with `SettleSnapshot` carrying the
    // post-settlement raw state. It is reached only through CALL and always reverts.
    //
    // The call order is fixed: after `settleAndRevert` reverts, the stored slots are still pre-classification,
    // so to get the post-classification key ledger (`lockedUpper` / `occupied` / `locked` / quota)
    // `classifyBallots(user, maxClassify)`, which writes state, must be called first, then the raw slots read.
    // Inside `eth_call` this leaves no trace (nothing is committed), but the reverse order returns
    // pre-classification values.

    function _snapshot(address user, uint32 maxClassify) internal returns (SettleSnap memory s) {
        (bool ok, bytes memory ret) =
            STAKING.call(abi.encodeWithSignature("settleAndRevert(address,uint32)", user, maxClassify));
        if (ok) revert PreviewNotReverted();
        if (ret.length < 4 + 32 * 11 || bytes4(ret) != SettleSnapshot.selector) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        // Eleven static fields, read word by word (one abi.decode of an 11-tuple is stack too deep)
        uint256[11] memory w;
        for (uint256 t = 0; t < 11; ++t) {
            assembly {
                mstore(add(w, mul(t, 0x20)), mload(add(add(ret, 0x24), mul(t, 0x20))))
            }
        }
        s.stake = uint96(w[0]);
        s.lastAt = uint40(w[1]);
        s.owed0 = w[2];
        s.owed1 = w[3];
        s.pool0 = w[4];
        s.pool1 = w[5];
        s.keyTail = uint32(w[6]);
        s.unreadyHead = uint32(w[7]);
        s.nCkpt = uint32(w[8]);
        s.more = w[9] != 0;
        s.held = w[10] != 0;
    }

    /// @inheritdoc ILensStake
    function previewClaimReward(address user, uint32 maxClassify)
        external
        returns (uint256 amount0, uint256 amount1, bool more, bool held)
    {
        SettleSnap memory s = _snapshot(user, maxClassify);
        return (s.owed0, s.owed1, s.more, s.held);
    }

    /// @inheritdoc ILensStake
    function previewUnstake(address user, uint32 maxClassify) external returns (UnstakePreview memory u) {
        SettleSnap memory s = _snapshot(user, maxClassify);
        u.stake = s.stake;
        u.more = s.more;
        u.held = s.held;
        // Classify first (writes state), then compute the key ledger from raw slots; otherwise W / X are
        // pre-classification
        IStaking(STAKING).classifyBallots(user, maxClassify);
        uint40 nowTs = uint40(block.timestamp);
        (u.lockedUpper, u.occupied) = _lockSplit(user, nowTs);
        u.locked = u.lockedUpper - u.occupied; // occupied + locked == lockedUpper
        u.free = u.stake > u.lockedUpper ? u.stake - u.lockedUpper : 0;
    }

    /// @dev `_lockedUpper` and the `occupied` value of `previewUnstake`, computed in one pass from raw slots
    function _lockSplit(address user, uint40 nowTs) internal view returns (uint256 upper, uint256 occupied) {
        uint32 tail = StakeRaw.keyTail(STAKING, user);
        if (tail == 0) return (0, 0);
        uint32 w = uint32(M + 2 + (Windows.B48 + DELTA - 1) / DELTA);
        uint32 lo = tail > w ? tail - w : 0;
        KeyRaw[] memory rs = StakeRaw.keysAt(STAKING, user, lo, tail);
        uint256 pt = Windows.per(nowTs, ORIGIN);
        for (uint256 t = 0; t < rs.length; ++t) {
            KeyRaw memory r = rs[t];
            if (uint256(r.g) + M + 2 <= pt) continue; // as in `_scanStart`: expired keys are skipped
            if (nowTs < Windows.lockEnd(r.g, ORIGIN)) {
                uint256 coef = uint256(r.c) - r.X - (r.ready ? r.W : 0);
                upper += coef;
                if (r.g >= pt) occupied += coef;
            }
        }
    }

    /// @inheritdoc ILensStake
    function previewQuota(address voter, uint256 mid, uint32 maxClassify) external returns (QuotaPreview memory q) {
        (,,, uint40 startTime) = IMarkets(MARKETS).brief(mid);
        SettleSnap memory s = _snapshot(voter, maxClassify);
        q.stake = s.stake;
        q.more = s.more;
        q.held = s.held;
        // The quota must be computed after classification: classify first (writes state), then ask StakeVote
        IStaking(STAKING).classifyBallots(voter, maxClassify);
        q.prev = StakeRaw.ballotRaw(STAKING, voter, mid).amount;
        q.q = IVoteAllowance(VOTE).quotaOf(voter, mid, startTime);
        uint40 nowTs = uint40(block.timestamp);
        (q.used,) = _lockSplit(voter, nowTs);
        q.used = q.used > q.prev ? q.used - q.prev : 0;
        q.hist = 0; // display only; in the split layout it is computed inside StakeVote and not exposed
    }

    /// @inheritdoc ILensStake
    /// @custom:impl `previewBoost`, assembled by this contract.
    /// The engine half (`_b1Sync` + settle only, no classification) stays in StakeFund's `boostSnapshot`;
    /// the second half (`_boostKeys` / `_boostOne`) is pure arithmetic, recomputed here from raw slots.
    /// The `S` that caps the boost is `stake`: `_settle` does not change `stake`, so the raw-slot value is the
    /// post-settlement value.
    function previewBoost(address user) external returns (BoostPreview memory b) {
        (bool held, uint40 stopAt, uint256 p0, uint256 p1) = _boostSnap(user);
        b.held = held;
        b.stopAt = stopAt;
        b.poolOwed0 = p0;
        b.poolOwed1 = p1;
        uint40 nowTs = uint40(block.timestamp);
        (b.keys, b.totalWeight) = _boostKeys(user, nowTs);
    }

    function _boostSnap(address user) internal returns (bool held, uint40 stopAt, uint256 p0, uint256 p1) {
        (bool ok, bytes memory ret) = STAKING.call(abi.encodeWithSignature("boostSnapshot(address)", user));
        if (ok) revert PreviewNotReverted();
        if (ret.length < 4 + 32 * 4 || bytes4(ret) != BoostSnapshot.selector) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        uint256[4] memory w;
        for (uint256 t = 0; t < 4; ++t) {
            assembly {
                mstore(add(w, mul(t, 0x20)), mload(add(add(ret, 0x24), mul(t, 0x20))))
            }
        }
        return (w[0] != 0, uint40(w[1]), w[2], w[3]);
    }

    /// @dev Recomputes `StakingPersonal._boostKeys` / `_boostOne` from raw slots with the same per-key filters and
    /// formulas; the key range is the fixed tail window of `_boostWindow`, with the `_scanStart` expiry test
    /// applied per key. A change to `_boostKeys` / `_boostOne` must be mirrored here in the same edit.
    /// Split into small helpers only to fit the legacy backend's 16-slot stack limit: this layout builds
    /// with via-IR, but tests must also compile under legacy.
    function _boostKeys(address user, uint40 nowTs) internal view returns (BoostKey[] memory keys, uint256 tw) {
        uint256 st = _boostPrincipal(user);
        KeyRaw[] memory rs = _boostWindow(user);
        if (rs.length == 0) return (new BoostKey[](0), st);
        uint256 lc = _boostLc(rs, nowTs);
        (keys, tw) = _boostFill(rs, nowTs, st, lc);
        // The 1x part is `stake - Lc`; `S = stake` only caps the boost (`cap` in `_boostFill`).
        // Same formula as `StakingPersonal._boostKeys`.
        tw += st > lc ? st - lc : 0; // display only; not used in any amount
    }

    /// @dev `stake`, the input to the 1x part
    function _boostPrincipal(address user) internal view returns (uint256 st) {
        st = StakeRaw.personalRaw(STAKING, user).stake;
    }

    /// @dev Fixed-length tail window of the key list
    function _boostWindow(address user) internal view returns (KeyRaw[] memory) {
        uint32 tail = StakeRaw.keyTail(STAKING, user);
        if (tail == 0) return new KeyRaw[](0);
        uint32 w = uint32(M + 2 + (Windows.B48 + DELTA - 1) / DELTA);
        return StakeRaw.keysAt(STAKING, user, tail > w ? tail - w : 0, tail);
    }

    /// @dev First loop of `_boostKeys`: sum of coef over the keys whose boost window contains `nowTs`
    function _boostLc(KeyRaw[] memory rs, uint40 nowTs) internal view returns (uint256 lc) {
        uint256 pt = Windows.per(nowTs, ORIGIN);
        for (uint256 t = 0; t < rs.length; ++t) {
            if (uint256(rs[t].g) + M + 2 <= pt) continue; // as in `_scanStart`
            if (!_inBoost(rs[t].g, nowTs)) continue;
            lc += uint256(rs[t].c) - rs[t].X - (rs[t].ready ? rs[t].W : 0);
        }
    }

    /// @dev Second loop of `_boostKeys` plus `_boostOne`
    function _boostFill(KeyRaw[] memory rs, uint40 nowTs, uint256 S, uint256 lc)
        internal
        view
        returns (BoostKey[] memory keys, uint256 tw)
    {
        uint256 pt = Windows.per(nowTs, ORIGIN);
        uint256 cap = S > lc ? S - lc : 0;
        keys = new BoostKey[](rs.length);
        uint256 c;
        for (uint256 t = 0; t < rs.length; ++t) {
            KeyRaw memory r = rs[t];
            if (uint256(r.g) + M + 2 <= pt) continue;
            if (!_inBoost(r.g, nowTs)) continue;
            if (!r.ready || r.W == 0) continue;
            uint256 bo = 99 * (r.W < cap ? r.W : cap);
            keys[c] = BoostKey(
                r.g,
                r.W,
                bo,
                99 * (r.W < S ? r.W : S) - bo,
                uint40(Windows.bnd(uint256(r.g) + 1, ORIGIN)),
                uint40(Windows.bnd(uint256(r.g) + 1 + M, ORIGIN))
            );
            tw += bo;
            unchecked {
                ++c;
            }
        }
        assembly {
            mstore(keys, c)
        }
    }

    /// @dev `sB <= nowTs < eB`
    function _inBoost(uint32 g, uint40 nowTs) internal view returns (bool) {
        return Windows.bnd(uint256(g) + 1, ORIGIN) <= nowTs && nowTs < Windows.bnd(uint256(g) + 1 + M, ORIGIN);
    }

    /// @inheritdoc ILensStake
    function keysOf(address user, uint256 from, uint256 count)
        external
        view
        returns (KeyInfo[] memory items, uint256 next)
    {
        uint256 total = StakeRaw.keyTail(STAKING, user);
        uint256 end;
        (end, next) = _bounds(from, count, total);
        uint256 n = end > from ? end - from : 0;
        items = new KeyInfo[](n);
        if (n == 0) return (items, next);
        // One batched read, not per key (per key would be 3 cross-contract calls each)
        KeyRaw[] memory rs = StakeRaw.keysAt(STAKING, user, uint32(from), uint32(end));
        for (uint256 j = 0; j < n; ++j) {
            KeyRaw memory r = rs[j];
            items[j] = KeyInfo(r.g, r.c, r.W, r.X, r.ready, uint40(Windows.lockEnd(r.g, ORIGIN)));
        }
    }

    /// @inheritdoc ILensStake
    function ballotState(address user, uint256 mid) external view returns (BallotInfo memory b) {
        BallotRaw memory r = StakeRaw.ballotRaw(STAKING, user, mid);
        uint256 g = Windows.per(r.R, ORIGIN);
        b.amount = r.amount;
        b.state = r.state;
        b.R = r.R;
        b.boostStart = uint40(Windows.bnd(g + 1, ORIGIN));
        b.boostEnd = uint40(Windows.bnd(g + 1 + M, ORIGIN));
        b.lockEnd = uint40(Windows.lockEnd(g, ORIGIN));
    }

    /// @inheritdoc ILensStake
    function classifyPending(address user, uint256 fromKey, uint256 maxKeys)
        external
        view
        returns (uint256 count, uint256 nextKey)
    {
        PersonalRaw memory p = StakeRaw.personalRaw(STAKING, user);
        uint40 nowTs = uint40(block.timestamp);
        uint256 j = fromKey > p.unreadyHead ? fromKey : p.unreadyHead;
        if (j >= p.keyTail) return (count, 0);
        // Same paging formula as `_bounds`: `end = count > total - from ? total : from + count`.
        // Do not compute `j + maxKeys` before comparing: with `maxKeys == type(uint256).max` the addition
        // overflows and the view panics, while views must not revert on any input. The `j >= p.keyTail`
        // check above returns early, so `p.keyTail - j` is computed only when j < p.keyTail.
        uint256 last = maxKeys > p.keyTail - j ? p.keyTail : j + maxKeys;
        KeyRaw[] memory rs = StakeRaw.keysAt(STAKING, user, uint32(j), uint32(last));
        for (uint256 t = 0; t < rs.length; ++t) {
            KeyRaw memory r = rs[t];
            if (Windows.bnd(r.g, ORIGIN) > nowTs || r.minPendingR > nowTs) continue;
            if (r.nDone >= r.nBallots) continue;
            uint256[] memory mids = StakeRaw.bucketRange(STAKING, user, r.g, r.nDone, r.nBallots);
            BallotRaw[] memory bs = StakeRaw.ballotsOf(STAKING, user, mids);
            for (uint256 i = 0; i < bs.length; ++i) {
                if (bs[i].R <= nowTs) ++count;
            }
        }
        return (count, last < p.keyTail ? last : 0);
    }

    /// @inheritdoc ILensStake
    function releaseState() external view returns (ReleaseInfo memory info) {
        info.a0 = _asset(0);
        info.a1 = _asset(1);
    }

    function _asset(uint256 i) internal view returns (AssetRelease memory x) {
        AssetRaw memory a = IStakeLedger(STAKE_LEDGER).assetRaw(i);
        x.asset = IStakeLedger(STAKE_LEDGER).ASSET(i);
        x.aCut = a.aCut;
        x.carry = a.carry;
        x.relCut = a.relCut;
        x.injected = a.injected;
        x.paidOut = a.paidOut;
        x.nInj = a.nInj;
        x.nRec = a.nRec;
        x.injIAct = a.injIAct;
        x.injIFull = a.injIFull;
        x.recIAct = a.recIAct;
        x.recIFull = a.recIFull;
    }

    /// @inheritdoc ILensStake
    function pendingBoundaries() external view returns (uint256) {
        return IStakeLedger(STAKE_LEDGER).pendingBoundaries();
    }

    /// @inheritdoc ILensStake
    function votingCase(uint256 mid) external view returns (VotingCaseInfo memory c) {
        (c.E, c.n, c.startTime, c.opened, c.g) = ISovereignVoting(VOTING).caseOf(mid);
        (uint96 topVotes, bool tie, uint8 leader, uint96 committed, uint96 revealed) =
            ISovereignVoting(VOTING).tallyOf(mid);
        c.topVotes = topVotes;
        c.tie = tie;
        c.leader = leader;
        c.committed = committed;
        c.revealed = revealed;
        (c.failed, c.winner) = ISovereignVoting(VOTING).verdictOf(mid);
    }

    /// @inheritdoc ILensStake
    function votingBallot(uint256 mid, address voter) external view returns (VotingBallotInfo memory b) {
        (uint96 amount, bool revealed, uint8 option) = ISovereignVoting(VOTING).ballotOf(mid, voter);
        b.amount = amount;
        b.revealed = revealed;
        b.option = option;
        b.commitHash = ISovereignVoting(VOTING).commitHashOf(mid, voter);
    }

    /// @inheritdoc ILensStake
    function votingVotesPage(uint256 mid, uint256 fromOption, uint256 count)
        external
        view
        returns (OptionVotes[] memory items, uint256 next)
    {
        (address creator,, uint8 n,) = IMarkets(MARKETS).brief(mid);
        uint256 total = creator == address(0) ? 0 : uint256(n) + 1;
        uint256 end;
        (end, next) = _bounds(fromOption, count, total);
        items = new OptionVotes[](end > fromOption ? end - fromOption : 0);
        for (uint256 o = fromOption; o < end; ++o) {
            items[o - fromOption] = OptionVotes(uint8(o), ISovereignVoting(VOTING).votesOf(mid, uint8(o)));
        }
    }
}
