// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PayOut, CommitItem} from "./UnrigTypes.sol";

/// @title IEcosystemFund
/// @notice Ecosystem Fund (WP Ch.6, "Ecosystem Fund"): holds 2.5 billion $UNRIG, released monthly, which the operator
/// may stake, vote with, or move out once released.
/// @dev Holds the 2.5 billion $UNRIG minted to it by the Token constructor. Released in 25 installments of 100 million:
/// the first at deployment, then one more every 30 days. Only released $UNRIG may be staked or moved out
/// (staked + withdrawn <= released). OPERATOR (a multisig, fixed at deployment) stakes, votes in Community
/// Sovereign Voting through the fund, and moves released $UNRIG and staking dividends out of the fund.
/// $UNRIG sent to the fund from outside is the surplus (balance - (TOTAL - withdrawn - staked)); it leaves only
/// through sweep and never counts towards available().
/// STAKING and VOTING are this version's staking-pool and vote contracts, fixed at deployment.
/// Every write entry point is OPERATOR only and reverts NotOperator for anyone else.
interface IEcosystemFund {
    // ----- OPERATOR only -----

    /// @notice Moves released $UNRIG out of the fund.
    /// @dev Reverts: NotOperator; ZeroAddress if `to` is the zero address; ExceedsReleased(amount, available) if
    /// amount > available().
    /// @param to The recipient.
    /// @param amount The amount; at most available().
    function withdraw(address to, uint256 amount) external;

    /// @notice Moves staking dividends, other assets, or the $UNRIG surplus out of the fund.
    /// @dev address(0) = native ETH. The fund's own 2.5 billion leaves only through withdraw; for TOKEN, sweep is
    /// bounded by surplus() and does not change withdrawn or staked.
    /// Reverts: NotOperator; ZeroAddress if `to` is the zero address; ExceedsSurplus(amount, surplus) if asset is TOKEN
    /// and amount > surplus(); TokenTransferFailed if the ETH or token transfer fails.
    /// @param asset The asset; address(0) = ETH.
    /// @param to The recipient.
    /// @param amount The amount.
    function sweep(address asset, address to, uint256 amount) external;

    /// @notice Stakes released $UNRIG of the fund in this version's Staking.
    /// @dev Reverts: NotOperator; ExceedsReleased(amount, available) if amount > available(); and Staking's errors.
    /// @param amount The amount; at most available().
    /// @param maxClassify Passed to Staking.stake.
    function stake(uint96 amount, uint32 maxClassify) external;

    /// @notice Unstakes $UNRIG of the fund from Staking; it returns to the fund.
    /// @dev Reverts: NotOperator, and Staking's errors.
    /// @param amount The amount.
    /// @param maxClassify Passed to Staking.unstake.
    function unstake(uint96 amount, uint32 maxClassify) external;

    /// @notice Claims the fund's staking dividends into the fund.
    /// @dev Reverts: NotOperator, and Staking's errors.
    /// @param out The pay-out rails (see PayOut).
    /// @param maxClassify Passed to Staking.claimReward.
    function claimReward(PayOut calldata out, uint32 maxClassify) external;

    /// @notice Commits a Community Sovereign Voting vote with the fund's stake.
    /// @dev Forwards to SovereignVoting.commit; its errors bubble up. Reverts: NotOperator.
    /// @param mid The market id.
    /// @param hash The commit hash, computed with voter = this fund.
    /// @param amount The vote amount.
    /// @param maxClassify Passed to Staking.
    function commit(uint256 mid, bytes32 hash, uint96 amount, uint32 maxClassify) external;

    /// @notice Commits several votes with the fund's stake.
    /// @dev Forwards to SovereignVoting.commitMany. Reverts: NotOperator.
    /// @param items The commits (see CommitItem).
    function commitMany(CommitItem[] calldata items) external;

    /// @notice Withdraws the fund's commit on market `mid`.
    /// @dev Forwards to SovereignVoting.withdrawCommit. Reverts: NotOperator.
    /// @param mid The market id.
    function withdrawCommit(uint256 mid) external;

    /// @notice Reveals the fund's vote on market `mid`.
    /// @dev Forwards to SovereignVoting.reveal. Reverts: NotOperator.
    /// @param mid The market id.
    /// @param option The voted option index.
    /// @param salt The salt used in the commit hash.
    function reveal(uint256 mid, uint8 option, bytes32 salt) external;

    // ----- Views (never revert) -----

    /// @notice The $UNRIG token.
    /// @return The token address.
    function TOKEN() external view returns (address);

    /// @notice The operator (a multisig), fixed at deployment.
    /// @return The operator address.
    function OPERATOR() external view returns (address);

    /// @notice This version's Staking contract.
    /// @return The Staking address.
    function STAKING() external view returns (address);

    /// @notice This version's SovereignVoting contract.
    /// @return The voting address.
    function VOTING() external view returns (address);

    /// @notice Deployment time; the release schedule counts from here.
    /// @return The start timestamp.
    function START() external view returns (uint40);

    /// @notice The fund's total $UNRIG.
    /// @return 2_500_000_000e18.
    function TOTAL() external pure returns (uint256);

    /// @notice One installment.
    /// @return 100_000_000e18.
    function MONTHLY() external pure returns (uint256);

    /// @notice Number of installments.
    /// @return 25.
    function MONTHS() external pure returns (uint256);

    /// @notice Length of one release month.
    /// @return 30 days, in seconds.
    function MONTH() external pure returns (uint256);

    /// @notice $UNRIG released so far.
    /// @dev min(25, 1 + floor((now - START) / 30 days)) * 100 million.
    /// @return The released amount.
    function released() external view returns (uint256);

    /// @notice $UNRIG moved out by withdraw.
    /// @return The withdrawn amount.
    function withdrawn() external view returns (uint256);

    /// @notice $UNRIG currently staked through the fund.
    /// @return The staked amount.
    function staked() external view returns (uint256);

    /// @notice What may still be staked or withdrawn.
    /// @dev released - withdrawn - staked.
    /// @return The available amount.
    function available() external view returns (uint256);

    /// @notice $UNRIG sent to the fund from outside, which only sweep moves.
    /// @dev balanceOf(this) - (TOTAL - withdrawn - staked), or 0.
    /// @return The surplus.
    function surplus() external view returns (uint256);

    // ----- Events -----

    /// @notice Released $UNRIG was moved out by withdraw.
    /// @param to The recipient.
    /// @param amount The amount.
    event Withdrawn(address indexed to, uint256 amount);

    /// @notice An asset was moved out by sweep.
    /// @param asset The asset; address(0) = ETH.
    /// @param to The recipient.
    /// @param amount The amount.
    event Swept(address indexed asset, address indexed to, uint256 amount);

    /// @notice The fund staked $UNRIG.
    /// @param amount The amount staked.
    /// @param stakedAfter staked() after the call.
    event FundStaked(uint256 amount, uint256 stakedAfter);

    /// @notice The fund unstaked $UNRIG.
    /// @param amount The amount unstaked.
    /// @param stakedAfter staked() after the call.
    event FundUnstaked(uint256 amount, uint256 stakedAfter);
}
