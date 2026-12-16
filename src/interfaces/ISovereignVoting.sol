// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {CommitItem, RevealItem} from "./UnrigTypes.sol";

/// @title ISovereignVoting
/// @notice Per-version Community Sovereign Voting: commit-reveal voting with staked $UNRIG and the per-market tally
/// that decides a market no other path has locked.
/// @dev The user entry points (commit, commitMany, withdrawCommit, reveal, revealFor) are nonReentrant.
/// Pure storage-read views never revert and take no reentrancy lock.
/// Commit hash = keccak256(abi.encode(block.chainid, address(SovereignVoting), mid, voter, option, salt)).
/// Commits are accepted in [E + 120 hours, E + 144 hours) and reveals in [E + 144 hours, E + 168 hours), E being the
/// market's endTime (WP Ch.4, "Timeline Overview").
interface ISovereignVoting {
    // ----- User entry points (ABI frozen) -----

    /// @notice Commits a blind vote of `amount` staked $UNRIG on market `mid`, or replaces the caller's commit.
    /// @dev The first commit of a market opens its case (the only place Outcome.commitGate is read); later commits
    /// need the commit phase. `amount` is the absolute new amount, escrowed in Staking until the end of the reveal
    /// phase through Staking.setVoteEscrow, whose errors bubble up unchanged.
    /// Reverts: ZeroVote if amount is 0; on the first commit, by Outcome.commitGate, MarketNotFound(mid),
    /// MarketNotEnded(mid), NotInCommitPhase or MarketLocked(source); on later commits NotInCommitPhase outside the
    /// commit phase.
    /// @param mid The market id.
    /// @param hash The commit hash (see the interface header).
    /// @param amount The vote amount (absolute, not added).
    /// @param maxClassify Passed to Staking: the most ballots it classifies in this call.
    function commit(uint256 mid, bytes32 hash, uint96 amount, uint32 maxClassify) external;

    /// @notice Commits several votes in one call.
    /// @dev Each item behaves like commit; if any item fails the whole call reverts.
    /// @param items The commits (see CommitItem).
    function commitMany(CommitItem[] calldata items) external;

    /// @notice Withdraws the caller's commit on market `mid` and releases its escrow.
    /// @dev Only during the commit phase. Reverts: NotInCommitPhase outside it (or if the case was never opened);
    /// NotCommitted if the caller has no commit.
    /// @param mid The market id.
    function withdrawCommit(uint256 mid) external;

    /// @notice Reveals the caller's vote on market `mid`.
    /// @dev Only during the reveal phase. Reverts: NotInRevealPhase outside it; NotCommitted if the caller has no
    /// commit; AlreadyRevealed if it was revealed; InvalidOption if option > n; HashMismatch if the hash of (option,
    /// salt) differs from the commit.
    /// @param mid The market id.
    /// @param option The voted option index (n = Void).
    /// @param salt The salt used in the commit hash.
    function reveal(uint256 mid, uint8 option, bytes32 salt) external;

    /// @notice Reveals votes on market `mid` on behalf of their voters.
    /// @dev Anyone may reveal for voters; an item failing with NOT_COMMITTED, ALREADY_REVEALED, INVALID_OPTION or
    /// HASH_MISMATCH is skipped and emits RevealSkipped. Reverts only NotInRevealPhase, for the whole call.
    /// @param mid The market id.
    /// @param items The votes to reveal (see RevealItem).
    /// @return status Each item's RevealStatus (uint8), in order.
    function revealFor(uint256 mid, RevealItem[] calldata items) external returns (uint8[] memory status);

    // ----- Pure storage-read views -----

    /// @notice The vote tally of market `mid`.
    /// @dev A case that was never opened returns all zeros, which reads as governance failure.
    /// @param mid The market id.
    /// @return topVotes Revealed votes of the leading option.
    /// @return tie Whether another option has as many revealed votes as the leader.
    /// @return leader The leading option index.
    /// @return committed Total committed votes.
    /// @return revealed Total revealed votes.
    function tallyOf(uint256 mid)
        external
        view
        returns (uint96 topVotes, bool tie, uint8 leader, uint96 committed, uint96 revealed);

    /// @notice Vote totals of the cases whose reveal phase ends in staking period g, read by Staking.
    /// @dev Period g = (E + 168 hours - ORIGIN) / 24 hours. Per case: a decided case adds topVotes to win and
    /// committed - topVotes to loss; a governance failure adds committed - revealed to loss.
    /// @param g The staking period index.
    /// @return win Votes on the winning side.
    /// @return loss Votes on the losing side or not revealed.
    function periodAgg(uint32 g) external view returns (uint96 win, uint96 loss);

    /// @notice The ballot of `voter` on market `mid`.
    /// @param mid The market id.
    /// @param voter The voter.
    /// @return amount The committed amount (0 = no ballot).
    /// @return revealed Whether it was revealed.
    /// @return option The revealed option index; 0 until revealed.
    function ballotOf(uint256 mid, address voter) external view returns (uint96 amount, bool revealed, uint8 option);

    /// @notice The current verdict of market `mid` by the tally.
    /// @dev failed = topVotes == 0 || tie (the same library function as the Outcome predicate).
    /// @param mid The market id.
    /// @return failed Whether the tally means governance failure.
    /// @return winner The leading option index; meaningful only when failed is false.
    function verdictOf(uint256 mid) external view returns (bool failed, uint8 winner);

    /// @notice The case record of market `mid`, copied from Outcome.commitGate at the first commit.
    /// @param mid The market id.
    /// @return E The market's endTime.
    /// @return n The number of creator options.
    /// @return startTime The market's startTime.
    /// @return opened Whether the case has been opened.
    /// @return g The staking period of the end of the reveal phase (see periodAgg); 0 if not opened.
    function caseOf(uint256 mid) external view returns (uint40 E, uint8 n, uint40 startTime, bool opened, uint32 g);

    /// @notice The commit hash of `voter` on market `mid`.
    /// @param mid The market id.
    /// @param voter The voter.
    /// @return The commit hash; 0 if none.
    function commitHashOf(uint256 mid, address voter) external view returns (bytes32);

    /// @notice Revealed votes for `option` on market `mid`.
    /// @dev Reads votes[mid][option]; pure storage read, never reverts; returns 0 for a case never opened or an
    /// out-of-range option. It lets the per-option vote shares that emerge as reveals come in
    /// (WP Ch.5, "Blind Voting") be read from state. The sum over o <= n of votesOf(mid, o) equals tallyOf's revealed:
    /// SovereignVoting._reveal adds each revealed amount to both (the total is stored by _revealPost), and the two
    /// writes must stay together. The per-case aggregate in storage is named votesAgg, so it does not clash with this
    /// getter.
    /// @param mid The market id.
    /// @param option The option index.
    /// @return The revealed votes.
    function votesOf(uint256 mid, uint8 option) external view returns (uint96);

    /// @notice This version's Staking contract, which escrows the votes.
    /// @return The Staking address.
    function STAKING() external view returns (address);

    /// @notice This version's Outcome contract.
    /// @return The Outcome address.
    function OUTCOME() external view returns (address);

    /// @notice Start of staking period 0 (constructor parameter U0).
    /// @return The origin timestamp.
    function ORIGIN() external view returns (uint256);

    // ----- Events -----

    /// @notice A vote was committed or its amount replaced.
    /// @param mid The market id.
    /// @param voter The voter.
    /// @param amount The committed amount.
    event VoteCommitted(uint256 indexed mid, address indexed voter, uint256 amount);

    /// @notice A commit was withdrawn.
    /// @param mid The market id.
    /// @param voter The voter.
    /// @param amount The withdrawn amount.
    event VoteWithdrawn(uint256 indexed mid, address indexed voter, uint256 amount);

    /// @notice A vote was revealed.
    /// @param mid The market id.
    /// @param voter The voter.
    /// @param option The voted option index.
    /// @param amount The vote amount.
    event VoteRevealed(uint256 indexed mid, address indexed voter, uint8 option, uint256 amount);

    /// @notice revealFor skipped an item.
    /// @param mid The market id.
    /// @param voter The voter of the item.
    /// @param reason Why it was skipped (enum RevealStatus).
    event RevealSkipped(uint256 indexed mid, address indexed voter, uint8 reason);
}
