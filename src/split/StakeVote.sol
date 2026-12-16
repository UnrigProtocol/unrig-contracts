// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {IUnrigToken} from "../interfaces/IUnrigToken.sol";
import {Windows} from "../lib/Windows.sol";
import {minterEffective} from "../interfaces/UnrigTypes.sol";
import {ZeroAddress, OnlyVoting, EscrowWindow, EscrowClosed} from "../interfaces/UnrigErrors.sol";

/// Tail window too narrow: `_lockedQ` reverts with this when the key list is truncated (`lo > 0`) and
/// `_scanStart` finds no expired key (`g + M + 2 <= per(nowTs)`) in the tail window of width `_keyWindow()`
error KeyWindowTooNarrow(uint32 keyTail, uint32 window);

/// @title IStakeFund
/// @notice The StakeFund functions used by StakeVote.
interface IStakeFund {
    function setVoteEscrow(
        address voter,
        uint256 mid,
        uint96 amount,
        uint40 revealEndAt,
        uint40 floorAt,
        uint32 maxClassify
    ) external;
    function extsloadMany(bytes32[] calldata slots) external view returns (bytes32[] memory);
}

/// @title StakeVote
/// @notice Vote ledger of the three-contract split layout (StakeLedger, StakeFund, StakeVote).
/// @dev SovereignVoting calls `setVoteEscrow` here; this contract applies the escrow window checks, then calls
/// StakeFund's `setVoteEscrow` with the same signature. StakeFund overrides its window gates as empty and, after
/// classification, calls back `quotaOf` here for the allowance check.
///
/// The allowance inputs held by StakeFund are read through its `extsloadMany` (the keyList window in one call,
/// the uk1 / uk2 slots of the keys from `_scanStart` on in one more; checkpoints and single fields one slot
/// per call) and computed in memory.
///
/// This contract is bound to StakeFund's storage layout: it reads `StakingPersonal`'s
/// `acct1`, `acct2`, `keyList`, `uk1`, `uk2`, `pballot`, `ckpt` by raw slot; the `S_*` constants must match
/// the compiler's storage layout. If any slot or bit width there changes, the decoding here must change in the
/// same edit.
/// @custom:security-contact security@unrig.io
contract StakeVote {
    // A `/*@off Struct.field*/` comment after a right shift marks the shift amount as that field's bit offset in
    // its slot.
    // ----- Slot numbers matching StakingPersonal (change together with its storage layout) -----
    uint256 private constant S_ACCT1 = 0;
    uint256 private constant S_ACCT2 = 1;
    uint256 private constant S_KEYLIST = 5;
    uint256 private constant S_UK1 = 6;
    uint256 private constant S_UK2 = 7;
    uint256 private constant S_PBALLOT = 8;
    uint256 private constant S_CKPT = 10;

    /// keccak256("unrig.lock.stakeVote")
    bytes32 private constant LOCK_SLOT = 0x33a00688b61d3525301a84090784fe0f75a81da02960016525bc96be5fed31fb;

    /// @notice SovereignVoting, the only caller of setVoteEscrow.
    address public immutable VOTING;
    /// @notice The personal fund ledger StakeFund.
    address public immutable FUND;
    /// @notice The staked token.
    address public immutable TOKEN;
    // Same values as in StakingBase.
    uint256 internal constant DELTA = Windows.B24;
    uint256 internal constant M = Windows.PERIODS;
    uint256 private constant H24 = Windows.B24;

    /// @notice The period origin.
    uint256 public immutable U0;
    /// @notice This version's minter index in the Token.
    uint32 public immutable MINTER_INDEX;

    /// Next-minter cache; kept here because the allowance is computed here
    struct NextCap {
        uint40 effAt;
        bool set;
    }

    NextCap private nextCap;

    modifier nonReentrant() {
        assembly {
            if tload(LOCK_SLOT) {
                mstore(0, 0xed3ba6a6) // Reentrant()
                revert(0x1c, 4)
            }
            tstore(LOCK_SLOT, 1)
        }
        _;
        assembly {
            tstore(LOCK_SLOT, 0)
        }
    }

    /// @dev Makes no external calls in the constructor and emits no events.
    /// Reverts, in this order: ZeroAddress if voting_, fund_ or token_ is the zero address; BadPeriod if u0_ fails
    /// Windows.checkPeriod.
    /// @param voting_ SovereignVoting, the only caller of setVoteEscrow.
    /// @param fund_ The personal fund ledger StakeFund.
    /// @param token_ The staked token.
    /// @param u0_ The period origin (same value as StakeFund's ORIGIN; not checked here).
    /// @param minterIndex_ This version's minter index in the Token (same value as StakeFund's MINTER_INDEX; not
    /// checked here).
    constructor(address voting_, address fund_, address token_, uint256 u0_, uint32 minterIndex_) {
        if (voting_ == address(0) || fund_ == address(0) || token_ == address(0)) {
            revert ZeroAddress();
        }
        Windows.checkPeriod(u0_);
        VOTING = voting_;
        FUND = fund_;
        TOKEN = token_;
        U0 = u0_;
        MINTER_INDEX = minterIndex_;
    }

    // ===== Entry points: `setVoteEscrow` (SovereignVoting only; same signature as in the single-contract
    // layout) and `quotaOf` =====

    /// @notice Same as IStaking.setVoteEscrow in the single-contract layout: applies the escrow window checks,
    /// then forwards to StakeFund.setVoteEscrow with the same arguments; StakeFund applies the allowance check
    /// after classification.
    /// @dev Reverts: OnlyVoting if the caller is not VOTING; EscrowClosed or EscrowWindow as in
    /// IStaking.setVoteEscrow; anything StakeFund.setVoteEscrow reverts with.
    /// @param voter The voter.
    /// @param mid The market id.
    /// @param amount The new escrowed amount.
    /// @param revealEndAt End of the market's reveal phase.
    /// @param floorAt The market's startTime, a lower bound of the stake history the allowance looks at.
    /// @param maxClassify The most ballots to classify in this call.
    function setVoteEscrow(
        address voter,
        uint256 mid,
        uint96 amount,
        uint40 revealEndAt,
        uint40 floorAt,
        uint32 maxClassify
    ) external nonReentrant {
        if (msg.sender != VOTING) revert OnlyVoting();
        uint40 nowTs = uint40(block.timestamp);

        (uint96 prevAmt, uint40 R, uint8 state) = _ballot(voter, mid);
        if (state != 0 && state != 1) revert EscrowClosed();

        if (amount <= prevAmt) {
            // Decrease, withdrawal or same-amount overwrite: constant steps, no advance, never reverts on allowance
            if (!(state == 1 && uint256(nowTs) + H24 < R)) revert EscrowClosed();
        } else {
            // Window check for an increase (including the first escrow)
            if (state == 0) {
                if (!Windows.escrowWindow(nowTs, revealEndAt)) revert EscrowWindow();
            } else if (!(uint256(nowTs) + H24 < R)) {
                revert EscrowClosed();
            }
            // The allowance check is not here: it must run after `_settleAndClassify`.
            // StakeFund's `_escrowQuotaGate` calls back `quotaOf` on this contract after classification.
        }

        // The storage owner (StakeFund) writes its own tables
        IStakeFund(FUND).setVoteEscrow(voter, mid, amount, revealEndAt, floorAt, maxClassify);
    }

    /// @notice Allowance of `voter` for market `mid`.
    /// @dev Called by StakeFund's `_escrowQuotaGate` and by LensStake's `previewQuota`. Not `view`: it can write
    /// the next-minter cache.
    /// @param voter The voter.
    /// @param mid The market id.
    /// @param floorAt The market's startTime, a lower bound of the stake history the allowance looks at.
    /// @return The allowance.
    function quotaOf(address voter, uint256 mid, uint40 floorAt) external returns (uint256) {
        uint40 nowTs = uint40(block.timestamp);
        (uint96 prevAmt,,) = _ballot(voter, mid);
        return _quota(voter, prevAmt, nowTs, floorAt);
    }

    // ===== Allowance (same formula as `StakingPersonal._quota`; inputs read from StakeFund) =====

    function _quota(address voter, uint96 prev, uint40 nowTs, uint40 floorAt) internal returns (uint256 q) {
        uint256 hist = _balBefore(voter, Windows.lookback(nowTs));
        (bool has, uint40 effAt) = _nextEffective();
        if (has) {
            uint256 t = effAt > floorAt ? effAt : floorAt;
            uint256 h2 = _balBefore(voter, t);
            if (h2 < hist) hist = h2;
        }
        // Same formula as `StakingPersonal._quota`. `quotaOf` can be called for any (voter, mid); once a ballot is
        // classified as correct its amount is in `W` and no longer counted in `_lockedQ`, so `lq` can be below
        // `prev`. The subtraction saturates at 0.
        uint256 lq = _lockedQ(voter, nowTs);
        uint256 used = lq > prev ? lq - prev : 0; // add back this market's previous amount (saturating)
        uint256 lit = hist > used ? (hist - used) / 10 : 0; // rounds down
        uint256 st = _stakeOf(voter);
        uint256 phys = st > used ? st - used : 0;
        q = lit < phys ? lit : phys;
    }

    /// @dev `_balBefore`: plain binary search over the checkpoints; each step reads one slot through a one-element
    /// `extsloadMany` call on `FUND` (`_ckKeyAt`), and `_balAt` reads the result slot the same way.
    ///
    /// Same semantics as `StakingPersonal._balBefore`: the last checkpoint with `at < p` (strictly less), or 0.
    function _balBefore(address u, uint256 p) internal view returns (uint256) {
        uint32 n = _nCkpt(u);
        if (n == 0) return 0;
        bytes32 base = keccak256(abi.encode(u, S_CKPT));
        uint32 lo = 0;
        uint32 hi = n;
        while (lo < hi) {
            uint32 mid = lo + (hi - lo) / 2;
            if (_ckKeyAt(base, mid) < p) lo = mid + 1;
            else hi = mid;
        }
        if (lo == 0) return 0;
        return _balAt(base, lo - 1);
    }

    /// @dev One slot per call; `FUND` is warm after the first call
    function _ckKeyAt(bytes32 base, uint32 i) internal view returns (uint256) {
        bytes32[] memory s_ = new bytes32[](1);
        s_[0] = keccak256(abi.encode(uint256(i), base));
        uint256 v = uint256(IStakeFund(FUND).extsloadMany(s_)[0]);
        // Ckpt{uint40 at; uint96 bal}: the search key is the low 40 bits
        return v & 0xFFFFFFFFFF;
    }

    function _balAt(bytes32 base, uint32 i) internal view returns (uint256) {
        bytes32[] memory s_ = new bytes32[](1);
        s_[0] = keccak256(abi.encode(uint256(i), base));
        return (
                uint256(IStakeFund(FUND).extsloadMany(s_)[0])
                >> 40 /*@off Ckpt.bal*/
            ) & ((1 << 96) - 1);
    }

    /// @dev `_lockedQ`: batch-reads a tail window of keys (keyList / uk1 / uk2, one slot each) and scans it in memory.
    /// Split into small helpers so that it also compiles within the legacy codegen's 16-slot stack limit.
    function _lockedQ(address u, uint40 nowTs) internal view returns (uint256) {
        uint32 tail = _keyTail(u);
        if (tail == 0) return 0;
        uint32 w = _keyWindow();
        uint32 lo = tail > w ? tail - w : 0;
        bytes32[] memory gRaw = _keyList(u, lo, tail);
        uint32 rel = _scanStart(gRaw, uint32(gRaw.length), nowTs);
        // Truncated (`lo > 0`): keys before the window are not read, so `_scanStart` must stop inside it;
        // if it reaches relative index 0 this reverts
        if (lo > 0 && rel == 0) revert KeyWindowTooNarrow(tail, w);
        if (rel >= gRaw.length) return 0;
        return _sumLocked(u, gRaw, rel, uint32(gRaw.length), nowTs);
    }

    /// @dev Reads only a fixed-width tail window, not all historical keys.
    ///
    /// Window width = `M + ceil(48h / Delta) + 3` (35 with M = 30, Delta = 24 hours). The derivation is in the function
    /// body: at most `M + ceil(48h / Delta) + 2` keys (34) are live, and the window must be strictly greater than that
    /// bound, hence the extra 1: the window must contain a key with `g + M + 2 <= per(nowTs)` for `_scanStart` to stop
    /// at; when the list is truncated and it does not, `_lockedQ` reverts with `KeyWindowTooNarrow`. 34 is not enough:
    /// it equals the live-key bound with no margin, and an account active in `M + ceil(48h / Delta) + 2` consecutive
    /// periods would be rejected by the guard as "window too narrow" and could not vote. `keyTail` only grows
    /// (`_register`), so reading all keys would cost O(account history). M and DELTA are constants, so the width is a
    /// compile-time constant (35).
    function _keyWindow() internal pure returns (uint32) {
        // The width is one more than the maximum number of simultaneously unexpired keys, so that the
        // truncated list contains an expired key to break on.
        // Bound: `_scanStart` stops at `g + M + 2 <= pt`, so the scanned keys have `g >= pt - M - 1`;
        // `g = per(revealEndAt)` and `Windows.escrowWindow` allows `R <= nowTs + 48h`, so the largest `g` is `pt + q`
        // (q = ceil(48h / Delta)). Hence at most `(pt + q) - (pt - M - 1) + 1 = M + q + 2` live keys, and the window
        // must exceed that => `M + q + 3`.
        // `StakingPersonal._lockedQ` applies the same `_scanStart` stop rule to the whole keyList, with no fixed-width
        // window; both must return the same result.
        uint256 w = M + 3 + (Windows.B48 + DELTA - 1) / DELTA;
        return uint32(w);
    }

    function _keyList(address u, uint32 lo, uint32 tail) internal view returns (bytes32[] memory) {
        bytes32 kb = keccak256(abi.encode(u, S_KEYLIST));
        bytes32[] memory ks = new bytes32[](tail - lo);
        for (uint32 j = lo; j < tail; ++j) {
            ks[j - lo] = keccak256(abi.encode(uint256(j), kb));
        }
        return IStakeFund(FUND).extsloadMany(ks);
    }

    /// @dev Same rule as `StakingPersonal._scanStart`: scan back from the tail and stop at `g + M + 2 <= per(nowTs)`.
    /// The `+2` margin and why it requires Delta >= 24 hours:
    ///
    /// The loop `break`s at the first key with `g + M + 2 <= per(t)`, which assumes
    /// keyList is ascending in g. keyList is appended in `StakingPersonal._register` in first-registration order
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
    function _scanStart(bytes32[] memory gRaw, uint32 tail, uint40 nowTs) internal view returns (uint32 j0) {
        uint256 pt = Windows.per(nowTs, U0);
        j0 = tail;
        while (j0 > 0) {
            if (uint256(uint32(uint256(gRaw[j0 - 1]))) + M + 2 <= pt) break;
            unchecked {
                --j0;
            }
        }
    }

    /// @dev `gRaw` is indexed by position within the window; `_sumLocked` uses only these relative indices, never the
    /// absolute j
    function _sumLocked(address u, bytes32[] memory gRaw, uint32 j0, uint32 tail, uint40 nowTs)
        internal
        view
        returns (uint256 s)
    {
        uint32 cnt = tail - j0;
        bytes32[] memory us = new bytes32[](uint256(cnt) * 2);
        {
            bytes32 b1 = keccak256(abi.encode(u, S_UK1));
            bytes32 b2 = keccak256(abi.encode(u, S_UK2));
            for (uint32 j = j0; j < tail; ++j) {
                uint256 g = uint32(uint256(gRaw[j]));
                uint256 i = uint256(j - j0) * 2;
                us[i] = keccak256(abi.encode(g, b1));
                us[i + 1] = keccak256(abi.encode(g, b2));
            }
        }
        bytes32[] memory uRaw = IStakeFund(FUND).extsloadMany(us);
        for (uint32 j = j0; j < tail; ++j) {
            if (nowTs < Windows.lockEnd(uint32(uint256(gRaw[j])), U0)) {
                uint256 i = uint256(j - j0) * 2;
                uint256 w1 = uint256(uRaw[i]);
                s += (w1 & ((1 << 96) - 1)) // c
                    - (uint256(uRaw[i + 1]) & ((1 << 96) - 1)) // X
                    - ((
                                w1
                                >> 96 /*@off UKey1.W*/
                            ) & ((1 << 96) - 1)); // W
            }
        }
    }

    /// @dev Lookback cap from the next minter's effective time; reads the public `minterAt` view on Token directly
    function _nextEffective() internal returns (bool has, uint40 effAt) {
        NextCap memory n = nextCap;
        if (n.set) return (true, n.effAt);
        (address minter, uint40 e) = IUnrigToken(TOKEN).minterAt(uint256(MINTER_INDEX) + 1);
        if (minter == address(0) || !minterEffective(e)) return (false, 0);
        nextCap = NextCap(e, true); // an effective time never changes once reached
        return (true, e);
    }

    // ===== Raw slot reads from StakeFund (layout: see the contract header; change together) =====

    function _one(bytes32 slot) internal view returns (uint256) {
        bytes32[] memory s = new bytes32[](1);
        s[0] = slot;
        return uint256(IStakeFund(FUND).extsloadMany(s)[0]);
    }

    function _ballot(address u, uint256 mid) internal view returns (uint96 amount, uint40 R, uint8 state) {
        uint256 w = _one(keccak256(abi.encode(mid, keccak256(abi.encode(u, S_PBALLOT)))));
        amount = uint96(w & ((1 << 96) - 1));
        R = uint40(
            (
                    w
                    >> 96 /*@off PBallot.R*/
                ) & 0xFFFFFFFFFF
        );
        state = uint8(
            (
                    w
                    >> 136 /*@off PBallot.state*/
                ) & 0xFF
        );
    }

    function _stakeOf(address u) internal view returns (uint256) {
        return _one(keccak256(abi.encode(u, S_ACCT1))) & ((1 << 96) - 1);
    }

    function _keyTail(address u) internal view returns (uint32) {
        return uint32(_one(keccak256(abi.encode(u, S_ACCT2))) & 0xFFFFFFFF);
    }

    function _nCkpt(address u) internal view returns (uint32) {
        return uint32(
            (
                    _one(keccak256(abi.encode(u, S_ACCT2)))
                    >> 64 /*@off Acct2.nCkpt*/
                ) & 0xFFFFFFFF
        );
    }
}
