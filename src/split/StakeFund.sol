// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {StakingBase, StakingCfg} from "../base/StakingBase.sol";
import {StakingPersonal} from "../base/StakingPersonal.sol";
import {ClipOp, PayOut, PersonalRaw, KeyRaw, BallotRaw} from "../interfaces/UnrigTypes.sol";
import {IStakeLedgerBoundary} from "./StakingSplit.sol";
// `SettleSnapshot` / `BoostSnapshot` are the payloads of the compute-then-revert path;
// `LensStake` decodes them by signature. Both are declared only in `UnrigErrors.sol`.
import {ZeroAddress, OnlyVoting, VoteQuotaExceeded, SettleSnapshot, BoostSnapshot} from "../interfaces/UnrigErrors.sol";

/// @dev Local minimal interface: the allowance query on StakeVote; not `view`, because StakeVote can write its
/// `nextCap` cache in `quotaOf` (the formula is there; the check stays here because it must run after classification)
interface IVoteAllowance {
    function quotaOf(address voter, uint256 mid, uint40 floorAt) external returns (uint256);
}

/// Composite views are not served by this contract: LensStake and StakeVote decode the raw slots themselves
error MovedToLens();

/// @title StakeFund
/// @notice Personal fund ledger of the three-contract split layout (StakeLedger, StakeFund, StakeVote).
/// @dev Differences from `StakingSplit`:
///
/// 1. The escrow window gates are overridden as empty; StakeVote applies them before calling.
///    The allowance gate calls back `StakeVote.quotaOf` (see `_escrowQuotaGate`).
///    `setVoteEscrow` accepts only the vote ledger `VOTE` as caller, while `VOTING_` is still the real SovereignVoting,
///    whose `ballotOf` / `verdictOf` classification reads; the two roles must not be one address.
///    The signature is the same on both hops (SovereignVoting -> StakeVote -> StakeFund).
/// 2. The previews revert with `MovedToLens()`; `settleAndRevert` and `boostSnapshot` return the settled state
///    and LensStake derives the preview fields.
/// 3. The composite views revert with `MovedToLens()`; `extsload` / `extsloadMany` expose raw storage,
///    which LensStake and StakeVote decode by storage layout.
///
/// The engine and accounting code is the same `StakingPersonal` source as in the single-contract layout.
/// @custom:security-contact security@unrig.io
contract StakeFund is StakingPersonal {
    /// @notice The global ledger StakeLedger.
    address public immutable LEDGER;
    /// @notice The vote ledger StakeVote, the only caller of setVoteEscrow.
    address public immutable VOTE;

    /// @dev Runs the StakingBase and StakingPersonal constructor checks; emits no events.
    /// Reverts, in this order: ZeroAddress if c.voting is the zero address; BadPeriod if c.u0 fails
    /// Windows.checkPeriod; ZeroAddress if c.token is the zero address; DecimalsNot18 if c.token does not have 18
    /// decimals; ZeroAddress if c.ledger or vote_ is the zero address.
    /// @param c The constructor arguments (see StakingCfg); c.asset0, c.asset1, c.converter and c.staking are
    /// ignored.
    /// @param vote_ The vote ledger StakeVote, the only caller of setVoteEscrow.
    constructor(StakingCfg memory c, address vote_) StakingBase(c) StakingPersonal(c) {
        if (c.ledger == address(0) || vote_ == address(0)) revert ZeroAddress();
        LEDGER = c.ledger;
        VOTE = vote_;
    }

    // ----- 1. Escrow gates: StakeVote does the window checks; the allowance check stays here -----

    /// @dev Only the vote ledger; `VOTING_` is used by classification to read the real SovereignVoting's `ballotOf` /
    /// `verdictOf`
    function _onlyEscrowCaller() internal view override {
        if (msg.sender != VOTE) revert OnlyVoting();
    }

    function _escrowDownGate(PBallot memory, uint40) internal view override {}

    function _escrowUpGate(PBallot memory, EsArg memory) internal view override {}

    /// @dev The allowance check must stay here: the order is
    /// `_settleAndClassify` -> `ClassifyFirst` -> then the allowance.
    /// Computing it in StakeVote before classification would read `W` / `X` before they are written,
    /// overstating `lockedQ` and understating the allowance, so an escrow accepted by Staking would be
    /// rejected here with `VoteQuotaExceeded`.
    /// The formula is in StakeVote; the check is here.
    function _escrowQuotaGate(EsArg memory g_, uint96) internal override {
        uint256 q = IVoteAllowance(VOTE).quotaOf(g_.voter, g_.mid, g_.floorAt);
        if (g_.amount > q) revert VoteQuotaExceeded(g_.amount, q);
    }

    // ----- 2. Post-settlement snapshots (in place of the previews) -----

    /// @notice Settles `user` (with up to `maxClassify` ballot classifications and the tail flush), then always
    /// reverts with SettleSnapshot carrying the settled raw state. LensStake calls it and decodes the revert data.
    /// @param user The account.
    /// @param maxClassify The most ballots to classify.
    function settleAndRevert(address user, uint32 maxClassify) external nonReentrant {
        uint40 nowTs = uint40(block.timestamp);
        (bool more, bool held) = _settleFlush(user, nowTs, maxClassify);
        Acct1 memory a1 = acct1[user];
        Acct2 memory a2 = acct2[user];
        uint256[2] memory ow = owed[user];
        uint256[2] memory po = poolOwed[user];
        revert SettleSnapshot(
            a1.stake, a1.lastAt, ow[0] / P, ow[1] / P, po[0], po[1], a2.keyTail, a2.unreadyHead, a2.nCkpt, more, held
        );
    }

    /// @notice First half of `previewBoost`; always reverts with BoostSnapshot. LensStake calls it and decodes the
    /// revert data.
    /// @dev Must match the first half of `StakingPersonal.previewBoost` line by line: `_b1Sync` -> `_settle` (settle
    /// only; no classification, no `_tailFlush`) -> return `held` / `lastAt` / `poolOwed`. The boost cap `S` is
    /// `stake`: `_settle` does not change `stake`, so the raw slot LensStake reads is the settled value.
    /// @param user The account.
    function boostSnapshot(address user) external nonReentrant {
        uint40 nowTs = uint40(block.timestamp);
        uint256[2] memory A = _b1Sync();
        bool held = _settle(user, A, nowTs);
        Acct1 memory a1 = acct1[user];
        uint256[2] memory po = poolOwed[user];
        revert BoostSnapshot(held, a1.lastAt, po[0], po[1]);
    }

    // ----- 3. Raw slot reads (in place of the composite views) -----

    /// @notice Raw read of one storage slot.
    /// @param slot The storage slot number.
    /// @return v The word stored at that slot.
    function extsload(bytes32 slot) external view returns (bytes32 v) {
        assembly {
            v := sload(slot)
        }
    }

    /// @notice Batch form of `extsload`: returns `sload(slots[i])` for every i.
    /// @dev StakeVote and LensStake (through `StakeRaw`) read StakeFund's storage with it.
    /// @param slots The storage slot numbers.
    /// @return out The words stored at those slots, in order.
    function extsloadMany(bytes32[] calldata slots) external view returns (bytes32[] memory out) {
        out = new bytes32[](slots.length);
        for (uint256 i = 0; i < slots.length; ++i) {
            bytes32 s = slots[i];
            bytes32 v;
            assembly {
                v := sload(s)
            }
            out[i] = v;
        }
    }

    // Composite views: the signatures exist only to satisfy `IStaking` and all revert;
    // LensStake decodes the raw slots from `extsloadMany` instead.
    /// @notice Not served in this layout: always reverts MovedToLens(); LensStake serves it from raw slots.
    function stakeOf(address) external pure override returns (uint256) {
        revert MovedToLens();
    }

    /// @notice Not served in this layout: always reverts MovedToLens(); LensStake serves it from raw slots.
    function owedOf(address) external pure override returns (uint256, uint256) {
        revert MovedToLens();
    }

    /// @notice Not served in this layout: always reverts MovedToLens(); LensStake serves it from raw slots.
    function poolOwedOf(address) external pure override returns (uint256, uint256) {
        revert MovedToLens();
    }

    /// @notice Not served in this layout: always reverts MovedToLens(); LensStake serves it from raw slots.
    function personalRaw(address) external pure override returns (PersonalRaw memory) {
        revert MovedToLens();
    }

    /// @notice Not served in this layout: always reverts MovedToLens(); LensStake serves it from raw slots.
    function keyAt(address, uint32) external pure override returns (KeyRaw memory) {
        revert MovedToLens();
    }

    /// @notice Not served in this layout: always reverts MovedToLens(); LensStake serves it from raw slots.
    function bucketAt(address, uint32, uint32) external pure override returns (uint256) {
        revert MovedToLens();
    }

    /// @notice Not served in this layout: always reverts MovedToLens(); LensStake serves it from raw slots.
    function ballotRaw(address, uint256) external pure override returns (BallotRaw memory) {
        revert MovedToLens();
    }

    // Previews: LensStake uses settleAndRevert / boostSnapshot instead
    /// @notice Not served in this layout: always reverts MovedToLens(); LensStake serves it from raw slots.
    function previewClaim(address, uint32) external pure override {
        revert MovedToLens();
    }

    /// @notice Not served in this layout: always reverts MovedToLens(); LensStake serves it from raw slots.
    function previewUnstake(address, uint32) external pure override {
        revert MovedToLens();
    }

    /// @notice Not served in this layout: always reverts MovedToLens(); LensStake serves it from raw slots.
    function previewQuota(address, uint256, uint40, uint32) external pure override {
        revert MovedToLens();
    }

    /// @notice Not served in this layout: always reverts MovedToLens(); LensStake serves it from raw slots.
    function previewBoost(address) external pure override {
        revert MovedToLens();
    }

    // ----- Constructor parameter getters -----

    function VOTING() external view override returns (address) {
        return VOTING_;
    }

    function TOKEN() external view override returns (address) {
        return TOKEN_;
    }

    function ORIGIN() external view override returns (uint256) {
        return U0;
    }

    /// @notice Forwards to StakeLedger.advance (see IStakeLedger.advance); same user entry point signature in
    /// every layout.
    /// @param maxSteps The most boundaries to process.
    /// @return Boundaries still pending.
    function advance(uint32 maxSteps) external nonReentrant returns (uint32) {
        return IStakeLedgerBoundary(LEDGER).advance(maxSteps);
    }

    // ----- Boundary hooks: cross-contract calls to StakeLedger -----

    function _b1Sync() internal override returns (uint256[2] memory) {
        return IStakeLedgerBoundary(LEDGER).sync();
    }

    function _b2AAtMany(uint32[] memory ks) internal view override returns (uint256[2][] memory) {
        return IStakeLedgerBoundary(LEDGER).aAtMany(ks);
    }

    function _b4WriteCut(int256 dStake, ClipOp[] memory ops, uint256[2] memory flushAmt, address from)
        internal
        override
    {
        IStakeLedgerBoundary(LEDGER).writeCut(dStake, ops, flushAmt, from);
    }

    function _b5Flush(uint256[2] memory amt, address from) internal override {
        IStakeLedgerBoundary(LEDGER).flush(amt, from);
    }

    function _b6Escrow(uint32 g, int256 dC, bool firstBallot) internal override {
        IStakeLedgerBoundary(LEDGER).escrow(g, dC, firstBallot);
    }

    function _b7PayReward(address to, uint256 a0, uint256 a1, PayOut memory out) internal override {
        IStakeLedgerBoundary(LEDGER).payReward(to, a0, a1, out);
    }

    // Next-minter cache: not used here, because the allowance (with `_nextEffective`) is computed in StakeVote
    function _capRead() internal pure override returns (bool, uint40) {
        return (false, 0);
    }

    function _capWrite(uint40) internal pure override {}
}
