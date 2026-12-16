// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title IEarlyRewards
/// @notice Early Rewards (WP Ch.6, "Early Rewards"): booked while the early stage runs, minted to users in monthly
/// installments after it ends.
/// @dev Deployed once together with the Token; no owner, not upgradeable.
/// Accrue first, mint on unlock:
/// - allocate: called by an effective minter (each version's Markets) right after Token.releaseAndMint for one
///   market; books the market's Early Rewards to that minter.
/// - credit: called by the same minter when a user claims the market's $UNRIG; books the user's share to the user.
/// - claim: anyone, for any user; mints the user's unlocked, unclaimed Early Rewards to the user through
///   Token.mintEarlyRewards. Nothing is minted before unlock, so locked Early Rewards cannot be transferred,
///   staked or used to vote, and Token.totalSupply counts only what has been minted.
/// For an effective minter, allocate and credit never revert: past the cap, after the early stage, or with
/// nothing eligible, allocate returns 0; credit books min(amount, held) and returns it.
interface IEarlyRewards {
    // ----- Minter entry points (caller must be a registered, effective minter of the Token) -----

    /// @notice Books the Early Rewards of one market's mint to the calling minter.
    /// @dev Uses the rule of quoteAllocate with mintedBefore = Token.minted() - totalMint, and records the end of the
    /// early stage if this mint reached STAGE_MINT. Reverts only NotMinter() / MinterNotEffective(effectiveAt) for a
    /// caller that is not an effective minter.
    /// @param participantMint The $UNRIG just minted for traders, creator and promoters (the market's mintVault).
    /// @param totalMint Everything just minted for the market (mintVault + mintTreasury + mintTeam).
    /// @return got The Early Rewards booked to the caller for this market (0 if none).
    function allocate(uint256 participantMint, uint256 totalMint) external returns (uint256 got);

    /// @notice Books Early Rewards held by the calling minter to `user`, locked until unlock.
    /// @dev Books min(amount, heldOf(caller)). Never reverts for an effective minter; emits CreditTruncated when
    /// amount > heldOf(caller). Reverts: NotMinter if the caller is not a registered minter;
    /// MinterNotEffective(effectiveAt) if it is not yet effective.
    /// @param user The account credited.
    /// @param amount The amount requested.
    /// @return credited The amount booked.
    function credit(address user, uint256 amount) external returns (uint256 credited);

    // ----- Anyone -----

    /// @notice Mints `user`'s unlocked and not yet claimed Early Rewards to `user`. Anyone may call.
    /// @param user The account.
    /// @return minted The amount minted (0 if none).
    function claim(address user) external returns (uint256 minted);

    /// @notice Records the end of the early stage if Token.minted() has reached STAGE_MINT and no end time is recorded
    /// yet.
    /// @dev Fallback for a minter that minted without calling allocate.
    /// @return endAt The recorded end time (0 if the stage has not ended).
    function markStageEnd() external returns (uint40 endAt);

    // ----- Pure / views (never revert) -----

    /// @notice The allocation rule, as a pure function of the state before the call.
    /// @dev eligible = min(totalMint, STAGE_MINT - mintedBefore) (0 if mintedBefore >= STAGE_MINT);
    /// got = min(CAP - allocatedBefore, floor(participantMint * 625 * eligible / (100 * totalMint)))
    /// (0 if totalMint == 0).
    /// @param participantMint The $UNRIG minted for traders, creator and promoters.
    /// @param totalMint Everything minted for the market.
    /// @param mintedBefore Token.minted() before this mint.
    /// @param allocatedBefore allocated() before this call.
    /// @return got The Early Rewards that allocate would book.
    function quoteAllocate(uint256 participantMint, uint256 totalMint, uint256 mintedBefore, uint256 allocatedBefore)
        external
        pure
        returns (uint256 got);

    /// @notice The $UNRIG token.
    /// @return The token address.
    function TOKEN() external view returns (address);

    /// @notice Cap on all Early Rewards.
    /// @return 5_000_000_000e18.
    function CAP() external pure returns (uint256);

    /// @notice Token.minted() at which the early stage ends.
    /// @return 1_000_000_000e18.
    function STAGE_MINT() external pure returns (uint256);

    /// @notice Numerator of the Early Rewards multiplier.
    /// @return 625.
    function MULTIPLIER_NUM() external pure returns (uint256);

    /// @notice Denominator of the Early Rewards multiplier.
    /// @return 100.
    function MULTIPLIER_DEN() external pure returns (uint256);

    /// @notice Number of monthly unlock installments.
    /// @return 12.
    function UNLOCK_MONTHS() external pure returns (uint256);

    /// @notice Length of one unlock month.
    /// @return 30 days, in seconds.
    function MONTH() external pure returns (uint256);

    /// @notice End time of the early stage.
    /// @dev Block time of the allocate or markStageEnd that recorded it.
    /// @return The end time; 0 while running.
    function stageEndAt() external view returns (uint40);

    /// @notice Total booked to minters.
    /// @return The total.
    function allocated() external view returns (uint256);

    /// @notice Total booked to users.
    /// @return The total.
    function credited() external view returns (uint256);

    /// @notice Total minted to users.
    /// @return The total.
    function claimedTotal() external view returns (uint256);

    /// @notice Early Rewards booked to `minter` and not yet credited to users.
    /// @param minter The minter.
    /// @return The amount held.
    function heldOf(address minter) external view returns (uint256);

    /// @notice The Early Rewards account of `user`.
    /// @dev unlocked = floor(credited * k / 12), k = whole MONTHs since stageEndAt, at most 12 (0 before the end).
    /// @param user The account.
    /// @return creditedAmt Total credited to the user.
    /// @return unlocked The part unlocked so far.
    /// @return claimed The part already minted to the user.
    /// @return claimable unlocked - claimed.
    function accountOf(address user)
        external
        view
        returns (uint256 creditedAmt, uint256 unlocked, uint256 claimed, uint256 claimable);

    // ----- Events -----

    /// @notice A minter booked a market's Early Rewards.
    /// @param minter The minter.
    /// @param participantMint The participants' part of the mint.
    /// @param totalMint The whole mint.
    /// @param got The Early Rewards booked (may be 0).
    event Allocated(address indexed minter, uint256 participantMint, uint256 totalMint, uint256 got);

    /// @notice A minter credited Early Rewards to a user.
    /// @param minter The minter.
    /// @param user The user.
    /// @param amount The amount booked.
    event Credited(address indexed minter, address indexed user, uint256 amount);

    /// @notice A credit asked for more than the minter held and was cut to what it held.
    /// @param minter The minter.
    /// @param user The user.
    /// @param requested The amount requested.
    /// @param credited The amount booked.
    event CreditTruncated(address indexed minter, address indexed user, uint256 requested, uint256 credited);

    /// @notice Unlocked Early Rewards were minted to a user.
    /// @param user The user.
    /// @param amount The amount minted.
    event Claimed(address indexed user, uint256 amount);

    /// @notice The early stage ended.
    /// @param at The end time.
    /// @param mintedAtEnd Token.minted() when the end was recorded.
    event StageEnded(uint40 at, uint256 mintedAtEnd);
}
