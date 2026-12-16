// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PayOut, KeyRaw, BallotRaw, PersonalRaw, GlobalRaw, AssetRaw, EntryRaw} from "./UnrigTypes.sol";

/// @title IStaking
/// @notice Per-version staking of $UNRIG: the personal ledger. Stakers share the dividend assets injected into the
/// pool, Community Sovereign Voting votes are escrowed here, and each vote adds a boost or a lock penalty once its
/// ballot is classified (WP Ch.5, "Rewards and Lock Penalties").
/// @dev Layouts: as one contract, Staking implements both IStaking and IStakeLedger (manifest stakeLedger == staking);
/// in the split layouts (StakingSplit + StakeLedger, and StakeFund + StakeVote + StakeLedger), IStakeLedger is
/// implemented by StakeLedger (global ledger plus custody and payout of the dividend assets), and the STAKING
/// constructor parameter of Markets and Converter points to it. Constructor-parameter getters present on both sides
/// are declared once in each interface; as one contract the implementation writes override(IStaking, IStakeLedger).
/// An account is settled up to now on every write; settlement stops at a ballot that has matured but is not yet
/// classified ("held"), and the maxClassify budget of each entry point bounds how many such ballots it classifies.
interface IStaking {
    // ----- User write entry points (signatures fixed across versions, manifest name staking) -----

    /// @notice Stakes `amount` $UNRIG from the caller.
    /// @dev Reverts: ZeroAmount if amount is 0; ClassifyFirst if settlement is held and maxClassify was not enough to
    /// release it; and the token's transfer failure.
    /// @param amount The amount to stake.
    /// @param maxClassify The most ballots to classify in this call.
    function stake(uint96 amount, uint32 maxClassify) external;

    /// @notice Unstakes `amount` $UNRIG to the caller.
    /// @dev Only the unlocked part may leave. Escrowed votes stay locked until the lock window after their reveal phase
    /// ends, except those classified as exempt, and those classified as correct once their whole key is classified.
    /// Reverts: ZeroAmount if amount is 0; ClassifyFirst as in stake; InsufficientUnlocked(amount, free, locked) if
    /// amount exceeds the unlocked part.
    /// @param amount The amount to unstake.
    /// @param maxClassify The most ballots to classify in this call.
    function unstake(uint96 amount, uint32 maxClassify) external;

    /// @notice Pays the caller's accrued dividends in both assets.
    /// @dev While settlement is held, pays only up to the stop point. Rounds down. Reverts: NothingToClaim if both
    /// assets are 0; RewardExceedsCredited(i) if the payout would exceed what was credited for asset i (a defensive
    /// check); and the payout errors of the chosen rails.
    /// @param out The pay-out rails (see PayOut).
    /// @param maxClassify The most ballots to classify in this call.
    function claimReward(PayOut calldata out, uint32 maxClassify) external;

    /// @notice Settles `user` and classifies up to `n` matured ballots.
    /// @dev Permissionless maintenance; the result does not depend on who calls or in how many calls.
    /// @param user The account.
    /// @param n The most ballots to classify.
    /// @return more Whether matured ballots remain unclassified.
    /// @return held Whether settlement is still held at an unclassified ballot.
    function classifyBallots(address user, uint32 n) external returns (bool more, bool held);

    // ----- Only this version's SovereignVoting (in the three-contract layout StakeFund accepts only StakeVote, which SovereignVoting calls with the same signature) -----

    /// @notice Sets the amount of `voter`'s stake escrowed for the vote on market `mid`.
    /// @dev Absolute target amount; revealEndAt = E + 168 hours; floorAt = the market's startTime.
    /// An increase (including the first escrow) is checked against the voting allowance
    /// (WP Ch.5, "Voting Eligibility and Allowance"); a decrease or withdrawal never fails on the allowance. Changes
    /// are accepted only while revealEndAt is more than 24 hours away.
    /// Reverts: OnlyVoting if the caller is not SovereignVoting (StakeVote in the three-contract layout); EscrowWindow
    /// if a first escrow comes outside the escrow window (Windows.escrowWindow); EscrowClosed if the ballot is already
    /// classified or revealEndAt is 24 hours away or less; ClassifyFirst as in stake; VoteQuotaExceeded(amount, quota)
    /// if an increase exceeds the allowance.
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
    ) external;

    // ----- Previews: run the execution code, then revert with PreviewClaim / PreviewUnstake / PreviewQuota / PreviewBoost carrying the result;
    //       they always revert and are not view - they write storage (including the transient lock) before reverting, so they can only be called with CALL (eth_call); under STATICCALL no result comes back.
    //       StakeFund (three-contract layout) implements all four as reverting MovedToLens(); LensStake uses StakeFund.settleAndRevert / boostSnapshot instead -----

    /// @notice What claimReward would pay `user`.
    /// @dev Always reverts PreviewClaim(amount0, amount1, more, held).
    /// @param user The account.
    /// @param maxClassify The most ballots to classify.
    function previewClaim(address user, uint32 maxClassify) external;

    /// @notice How much `user` could unstake.
    /// @dev Always reverts PreviewUnstake with the stake, the free and locked parts, and the classification state.
    /// @param user The account.
    /// @param maxClassify The most ballots to classify.
    function previewUnstake(address user, uint32 maxClassify) external;

    /// @notice The voting allowance of `voter` for market `mid`.
    /// @dev Always reverts PreviewQuota(q, hist, stake, used, prev, more, held).
    /// @param voter The voter.
    /// @param mid The market id.
    /// @param floorAt The market's startTime.
    /// @param maxClassify The most ballots to classify.
    function previewQuota(address voter, uint256 mid, uint40 floorAt, uint32 maxClassify) external;

    /// @notice The boosts of `user` in effect now.
    /// @dev Always reverts PreviewBoost with one entry per boosted key and the settlement state.
    /// @param user The account.
    function previewBoost(address user) external;

    // ----- Raw storage views and getters of the personal ledger (a getter returns the raw fields of one record, no computation);
    //       StakeFund reverts all of them with MovedToLens() and LensStake reads its slots through StakeRaw -----

    /// @notice The staked amount of `user`.
    /// @param user The account.
    /// @return The staked amount.
    function stakeOf(address user) external view returns (uint256);

    /// @notice Dividends of `user` settled and not yet paid.
    /// @param user The account.
    /// @return owed0 Asset 0, raw value scaled by P.
    /// @return owed1 Asset 1, raw value scaled by P.
    function owedOf(address user) external view returns (uint256 owed0, uint256 owed1);

    /// @notice Dividends earned by the clipped part of `user`'s boosts, which go back to the pool as recycled rewards
    /// (RewardRecycled kind 2) instead of to the user.
    /// @dev Storage name poolOwed. A boost is clipped where it exceeds the stake minus the locked votes.
    /// @param user The account.
    /// @return owed0 Asset 0, raw value scaled by P.
    /// @return owed1 Asset 1, raw value scaled by P.
    function poolOwedOf(address user) external view returns (uint256 owed0, uint256 owed1);

    /// @notice Raw personal record of `user`.
    /// @dev The key count is personalRaw.keyTail (there is no keyCount).
    /// @param user The account.
    /// @return The raw record (see PersonalRaw).
    function personalRaw(address user) external view returns (PersonalRaw memory);

    /// @notice Raw record of the j-th key (staking period of ballot reveal ends) of `user`, in registration order.
    /// @dev j >= keyTail returns all zeros.
    /// @param user The account.
    /// @param j The key index.
    /// @return The raw key record (see KeyRaw).
    function keyAt(address user, uint32 j) external view returns (KeyRaw memory);

    /// @notice Market id of ballot i of key g of `user`.
    /// @dev [nDone, nBallots) is the unclassified range; out of range returns 0.
    /// @param user The account.
    /// @param g The key (staking period).
    /// @param i The ballot index within the key.
    /// @return mid The market id.
    function bucketAt(address user, uint32 g, uint32 i) external view returns (uint256 mid);

    /// @notice Raw ballot of `user` on market `mid`.
    /// @param user The account.
    /// @param mid The market id.
    /// @return The raw ballot (see BallotRaw).
    function ballotRaw(address user, uint256 mid) external view returns (BallotRaw memory);

    // ----- Constructor-parameter getters (U0 is exposed as ORIGIN()) -----

    /// @notice This version's SovereignVoting contract.
    /// @return The voting address.
    function VOTING() external view returns (address);

    /// @notice The $UNRIG token.
    /// @return The token address.
    function TOKEN() external view returns (address);

    /// @notice Start of staking period 0.
    /// @return The origin timestamp.
    function ORIGIN() external view returns (uint256);

    /// @notice This version's minter index in the Token; the next index's effective time caps the allowance lookback.
    /// @return The minter index.
    function MINTER_INDEX() external view returns (uint32);
    // The split layout also has (only when split, not in this interface): function LEDGER() external view returns (address);
    // CONVERTER() and ASSET(i) belong to the side that holds the dividend assets, see IStakeLedger (the split personal-ledger Staking has neither).

    // ----- Events (personal ledger side) -----

    /// @notice $UNRIG was staked.
    /// @param user The staker.
    /// @param amount The amount staked.
    /// @param stakeAfter The stake after the call.
    event Staked(address indexed user, uint256 amount, uint256 stakeAfter);

    /// @notice $UNRIG was unstaked.
    /// @param user The staker.
    /// @param amount The amount unstaked.
    /// @param stakeAfter The stake after the call.
    event Unstaked(address indexed user, uint256 amount, uint256 stakeAfter);

    /// @notice Dividends were paid.
    /// @param user The staker.
    /// @param amount0 Asset 0 paid.
    /// @param amount1 Asset 1 paid.
    event RewardPaid(address indexed user, uint256 amount0, uint256 amount1);

    /// @notice A vote escrow was set.
    /// @param voter The voter.
    /// @param mid The market id.
    /// @param amount The escrowed amount after the call.
    event VoteEscrowSet(address indexed voter, uint256 indexed mid, uint256 amount);

    /// @notice A matured ballot was classified.
    /// @param voter The voter.
    /// @param mid The market id.
    /// @param state The class (enum BallotState).
    /// @param amount The ballot amount.
    event BallotClassified(address indexed voter, uint256 indexed mid, uint8 state, uint256 amount);

    /// @notice The boost of one key was rebased after the stake changed.
    /// @param voter The voter.
    /// @param g The key (staking period).
    /// @param boostBefore The boost before.
    /// @param boostAfter The boost after.
    event BoostRebased(address indexed voter, uint32 g, uint256 boostBefore, uint256 boostAfter);
}

/// @title IStakeLedger
/// @notice Per-version staking: the global ledger. Receives the dividend assets, releases them to stakers over time,
/// and processes the staking-period boundaries.
interface IStakeLedger {
    // ----- Permissionless entry points (signatures fixed across versions, manifest name stakeLedger) -----

    /// @notice Credits dividend assets sent to the ledger and not yet credited.
    /// @dev First compares asset only with ASSET(0) and ASSET(1); if it is not supported, makes no call to it, emits
    /// InjectIgnored and returns 0. Never reverts for any storage state; constant steps; does not advance.
    /// @param asset The asset.
    /// @return credited The amount credited (0 if none).
    function inject(address asset) external returns (uint256 credited);

    /// @notice Processes up to `maxSteps` pending staking-period boundaries.
    /// @param maxSteps The most boundaries to process.
    /// @return remaining Boundaries still pending.
    function advance(uint32 maxSteps) external returns (uint32 remaining);

    /// @notice Number of staking-period boundaries waiting to be processed.
    /// @dev At most 33; when above 3 the frontend asks the user to send an advance first.
    /// @return The pending count.
    function pendingBoundaries() external view returns (uint256);

    /// @notice Raw global record.
    /// @dev The raw fields of the cut slot (cutAt, D, pDone, lastFlag).
    /// @return The raw record (see GlobalRaw).
    function globalRaw() external view returns (GlobalRaw memory);

    /// @notice Raw record of dividend asset i.
    /// @dev i >= 2 returns all zeros.
    /// @param i The asset index.
    /// @return The raw record (see AssetRaw).
    function assetRaw(uint256 i) external view returns (AssetRaw memory);

    /// @notice Raw release entry n of asset i.
    /// @dev isRec false reads inj[i][n], true reads rec[i][n]; entries are numbered from 1, and 0 or out of range
    /// returns all zeros.
    /// @param i The asset index.
    /// @param isRec Whether to read the recycled list instead of the injected list.
    /// @param n The entry number.
    /// @return The raw entry (see EntryRaw).
    function entryRaw(uint256 i, bool isRec, uint32 n) external view returns (EntryRaw memory);

    /// @notice Dividend asset i.
    /// @dev i >= 2 returns 0.
    /// @param i The asset index.
    /// @return The asset address.
    function ASSET(uint256 i) external view returns (address);

    // ----- Constructor-parameter getters (as one contract they are the same functions as in IStaking) -----

    /// @notice The Converter used for dividend payouts.
    /// @return The Converter address.
    function CONVERTER() external view returns (address);

    /// @notice This version's SovereignVoting contract.
    /// @return The voting address.
    function VOTING() external view returns (address);

    /// @notice The $UNRIG token.
    /// @dev The split layout uses it only for the constructor check ASSET(i) != TOKEN.
    /// @return The token address.
    function TOKEN() external view returns (address);

    /// @notice Start of staking period 0.
    /// @return The origin timestamp.
    function ORIGIN() external view returns (uint256);
    // The split layout also has (only when split, not in this interface): function STAKING() external view returns (address); // the personal-ledger Staking

    // ----- Events (global ledger side; emitted by StakeLedger when split, same signatures) -----

    /// @notice Dividends were credited.
    /// @param asset The asset.
    /// @param amount The amount credited.
    /// @param period The staking period of the injection.
    event RewardInjected(address indexed asset, uint256 amount, uint32 period);

    /// @notice inject was called with an unsupported asset.
    /// @param asset The asset.
    event InjectIgnored(address asset);

    /// @notice Dividends were put back for release to stakers.
    /// @param asset The asset.
    /// @param period The staking period of the entry.
    /// @param amount The amount.
    /// @param kind enum RecycleKind: 0 = the share of a key's losing votes at the end of their lock window, 1 =
    /// released while nothing was staked, 2 = an account's clipped-boost dividends written back.
    /// @param from The account for kind 2; address(0) otherwise.
    event RewardRecycled(address indexed asset, uint32 period, uint256 amount, uint8 kind, address from);

    /// @notice A staking-period boundary was processed.
    /// @param k The boundary index.
    /// @param a0 Accumulator of asset 0 at the boundary.
    /// @param a1 Accumulator of asset 1 at the boundary.
    /// @param dBefore Total weight before.
    /// @param dAfter Total weight after.
    event BoundaryProcessed(uint32 k, uint256 a0, uint256 a1, uint128 dBefore, uint128 dAfter);

    /// @notice A defensive clamp applied, always toward paying less; nothing reverts.
    /// @param g The key (staking period).
    /// @param where_ 0 = the vote totals of period g exceeded the escrowed amount (x = win, y = loss, z = escrowed);
    /// 1 = the losing-vote share of key g hit the releasable amount (x = asset index, y = accumulator increase,
    /// z = losing votes).
    /// @param x See where_.
    /// @param y See where_.
    /// @param z See where_.
    event AggClamped(uint32 g, uint8 where_, uint256 x, uint256 y, uint256 z);
}
