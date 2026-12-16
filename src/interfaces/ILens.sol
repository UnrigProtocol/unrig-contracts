// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Entry, ClaimItem, PayOut, ItemResult, Receipt, PreviewBlock} from "./UnrigTypes.sol";
import "./LensTypes.sol";

/// @title ILensCore
/// @notice Lens entry point (manifest name lens): versions, roles, the Token, markets' status and result
/// determination. Frontends and indexers register only this address per version.
/// @dev Applies to ILensCore, ILensMarkets and ILensStake. Per-version Lens: the query layer whose layout is fixed
/// across versions. Fixed unit = (manifest name, function signature including return types and mutability). Three
/// names: lens / lens.markets / lens.stake. The layout is fixed from the first deployment. When not split, all three
/// names point to the same address. No storage, holds no tokens, writes no state, emits no events, has no switches;
/// callable in any state. Paginated reads return (items, next) (bondPage returns a head first); for count > 0,
/// next == 0 means there is no next page. count == 0 returns an empty array; next is then the (clamped) start index
/// when it is inside the range, otherwise 0 (referralItems, served by Settlement, returns next = from for count == 0
/// in every case). classifyPending returns (count, nextKey) instead of (items, next) and starts at
/// max(fromKey, unreadyHead). Frontends use Multicall3 for batches of plain forwarding reads; Lens has no batch
/// variants.
interface ILensCore {
    /// @notice This version's manifest: the address behind each manifest name.
    /// @return minterIndex This version's minter index in the Token.
    /// @return entries The manifest entries (see Entry).
    function manifest() external view returns (uint32 minterIndex, Entry[] memory entries);

    /// @notice Whether this version can create markets.
    /// @return effectiveAt When this version's Markets became (or becomes) an effective minter.
    /// @return effective Whether it is effective now.
    /// @return nextEffectiveAt When the next registered minter becomes effective; 0 if there is none.
    /// @return newMarketsStopped Admin's switch.
    function versionStatus()
        external
        view
        returns (uint40 effectiveAt, bool effective, uint40 nextEffectiveAt, bool newMarketsStopped);

    /// @notice Admin's fixed addresses.
    /// @return The addresses (see AdminInfo).
    function adminInfo() external view returns (AdminInfo memory);

    /// @notice The Token's supply and ledger figures.
    /// @return The figures (see TokenInfo).
    function tokenInfo() external view returns (TokenInfo memory);

    /// @notice A page of the Token's minter registry.
    /// @param from The first index of the page.
    /// @param count The page size.
    /// @return items The minters (see MinterInfo).
    /// @return next The start of the next page, or 0 if there is none.
    function mintersPage(uint256 from, uint256 count) external view returns (MinterInfo[] memory items, uint256 next);

    /// @notice Forwards Admin.promoterId.
    /// @param p The address.
    /// @return The promoter id; 0 = not registered.
    function promoterId(address p) external view returns (uint32);

    /// @notice A page of market status rows, by market id.
    /// @dev Market ids start at 1; a fromMid of 0 reads from 1.
    /// @param fromMid The first market id of the page.
    /// @param count The page size.
    /// @return items The rows (see MarketStatus).
    /// @return next The start of the next page, or 0 if there is none.
    function marketStatusPage(uint256 fromMid, uint256 count)
        external
        view
        returns (MarketStatus[] memory items, uint256 next);

    /// @notice Forwards Outcome.resolution.
    /// @param mid The market id.
    /// @return status The resolution status (enum Status).
    /// @return result The result option index (n = Void).
    /// @return source The result source (enum Source).
    /// @return lockAt When the result locked; 0 otherwise.
    function resolution(uint256 mid) external view returns (uint8 status, uint8 result, uint8 source, uint40 lockAt);

    /// @notice Outcome.phase as a struct.
    /// @param mid The market id.
    /// @return The phase (see PhaseInfo).
    function phase(uint256 mid) external view returns (PhaseInfo memory);

    /// @notice Forwards Outcome.localView.
    /// @param mid The market id.
    /// @return The local reporting state (see LocalInfo).
    function localReport(uint256 mid) external view returns (LocalInfo memory);

    /// @notice A page of the UMA requests of market `mid`, one per option, Void included.
    /// @dev A nonexistent market returns an empty page.
    /// @param mid The market id.
    /// @param fromOption The first option index of the page.
    /// @param count The page size.
    /// @return items The requests (see UmaRequestInfo).
    /// @return next The start of the next page, or 0 if there is none.
    function umaRequests(uint256 mid, uint256 fromOption, uint256 count)
        external
        view
        returns (UmaRequestInfo[] memory items, uint256 next);

    /// @notice Forwards Outcome.PROTOCOL_CLAUSE.
    /// @return The Standard Protocol Clause.
    function protocolClause() external view returns (bytes memory);
}

/// @title ILensMarkets
/// @notice Lens for markets, positions, quotes, settlement and claims (manifest name lens.markets).
interface ILensMarkets {
    /// @notice Forwards Markets.marketView.
    /// @param mid The market id.
    /// @return The market view (see MarketInfo).
    function market(uint256 mid) external view returns (MarketInfo memory);

    /// @notice A page of the options of market `mid` (Void has no option record and is not included).
    /// @dev A nonexistent market returns an empty page.
    /// @param mid The market id.
    /// @param from The first index of the page.
    /// @param count The page size.
    /// @return items The options (see OptionInfo).
    /// @return next The start of the next page, or 0 if there is none.
    function optionsPage(uint256 mid, uint256 from, uint256 count)
        external
        view
        returns (OptionInfo[] memory items, uint256 next);

    /// @notice Reads several position keys of `user` in market `mid` in one call.
    /// @dev The position key is (user, option, pid).
    /// There is no per-user key table on chain (it would add a cold storage write of about 22k gas for every new key
    /// just to save frontends one event aggregation), so key lists come from events and amounts from state: frontends
    /// and indexers collect the key set from BoughtIn / Exit events, then pass the (option, pid) keys here in one call
    /// to read the amounts. Not paginated: the item count is the length of the caller's array. An out-of-range or
    /// nonexistent key returns an item with zero amounts (as positionView; never reverts); the returned array is
    /// aligned with the input. `claimed` is filled by this function through a staticcall to
    /// Settlement.positionClaimedOf(mid, user, pid) (Markets always returns false there; for pid == 0 it gives the
    /// same answer as claimedOf(mid, user) & 1).
    /// @param mid The market id.
    /// @param user The position owner.
    /// @param keys The (option, pid) keys.
    /// @return items One position per key, in order (see PositionInfo).
    function positionsByKeys(uint256 mid, address user, PositionKey[] calldata keys)
        external
        view
        returns (PositionInfo[] memory items);
    // There is no single-key read: pass keys of length 1; the gas equals one forward.

    /// @notice Forwards Markets.userMarketView.
    /// @dev The refund always equals netOwed (= remaining principal + penalties paid).
    /// To show penalties paid, compute netOwed - the sum of the user's current position principals; no separate amount
    /// is stored that could be counted twice.
    /// @param mid The market id.
    /// @param user The account.
    /// @return netOwed The refund amount.
    function userMarket(uint256 mid, address user) external view returns (uint256 netOwed);

    /// @notice Both weight sets of market `mid` in one view.
    /// @dev Profit side WP Ch.1, "1.1 Risk Duration Integral (T_acc)", WP Ch.2, WP Ch.6, "Distribution"; referral side
    /// WP Ch.7; never reverts.
    /// @param mid The market id.
    /// @return The weights (see WeightInfo).
    function weights(uint256 mid) external view returns (WeightInfo memory);

    /// @notice A page of a promoter's weights and claimed bits on each option of market `mid`, Void included.
    /// @dev The page cursor is the option number + 1. `claimed` = (Settlement.referralClaimedOf(mid, pid) >> option)
    /// & 1, filled by this function through a staticcall (Markets always returns false there); pid =
    /// ADMIN.promoterId(promoter), and amounts are 0 when the promoter is not registered.
    /// @param mid The market id.
    /// @param promoter The promoter address.
    /// @param fromOption The first option index of the page.
    /// @param count The page size.
    /// @return items The referral accounts (see PromoterOptionInfo).
    /// @return next The start of the next page, or 0 if there is none.
    function promoterOptionsPage(uint256 mid, address promoter, uint256 fromOption, uint256 count)
        external
        view
        returns (PromoterOptionInfo[] memory items, uint256 next);

    /// @notice The bond-pool summary of market `mid` for `user`, then a page of its options' bonds, Void included.
    /// @dev A nonexistent market returns an empty head and page.
    /// @param mid The market id.
    /// @param user The account.
    /// @param fromOption The first option index of the page.
    /// @param count The page size.
    /// @return head The summary (see BondHead).
    /// @return items The options' bonds (see BondOptionInfo).
    /// @return next The start of the next page, or 0 if there is none.
    function bondPage(uint256 mid, address user, uint256 fromOption, uint256 count)
        external
        view
        returns (BondHead memory head, BondOptionInfo[] memory items, uint256 next);

    /// @notice Forwards Markets.textRef.
    /// @param mid The market id.
    /// @return textHash keccak256 of the encoded market text.
    /// @return length Byte length of the encoded market text.
    /// @return chunks The chunk contracts holding it.
    function textRef(uint256 mid) external view returns (bytes32 textHash, uint32 length, address[] memory chunks);

    /// @notice Forwards Markets.marketText.
    /// @param mid The market id.
    /// @return abi.encode(title, description, optionLabels).
    function marketText(uint256 mid) external view returns (bytes memory);

    /// @notice Forwards Markets.quoteBuyIn unchanged.
    /// @dev code is enum QuoteCode. snap = the entry snapshot T_acc this buy-in would receive.
    /// @param mid The market id.
    /// @param i The option index.
    /// @param amount The amount.
    /// @return code The first failing check (enum QuoteCode); 0 = OK.
    /// @return snap The entry snapshot T_acc.
    /// @return reserveRequested The $UNRIG minting quota the buy-in would request.
    function quoteBuyIn(uint256 mid, uint8 i, uint256 amount)
        external
        view
        returns (uint8 code, uint256 snap, uint256 reserveRequested);

    /// @notice Forwards Markets.quoteExit.
    /// @dev The position is identified by (option, pid).
    /// @param mid The market id.
    /// @param user The position owner.
    /// @param i The option index.
    /// @param pid The promoter id of the position key.
    /// @param h The principal to exit.
    /// @return code The first failing check (enum QuoteCode); 0 = OK.
    /// @return penalty The exit penalty.
    /// @return net The net amount paid.
    /// @return released The $UNRIG reservation released.
    function quoteExit(uint256 mid, address user, uint8 i, uint32 pid, uint256 h)
        external
        view
        returns (uint8 code, uint256 penalty, uint256 net, uint256 released);

    /// @notice Settlement.record as a struct.
    /// @param mid The market id.
    /// @return The settlement record (see SettlementRecordInfo).
    function settlementRecord(uint256 mid) external view returns (SettlementRecordInfo memory);

    /// @notice Forwards Settlement.entitlementOf.
    /// @param mid The market id.
    /// @param user The account.
    /// @return The entitlement (see Entitlement).
    function claimBreakdown(uint256 mid, address user) external view returns (Entitlement memory);

    /// @notice Forwards Settlement.referralItems.
    /// @param mid The market id.
    /// @param promoter The promoter address.
    /// @param from The first option index of the page.
    /// @param count The page size.
    /// @return items The referral items (see ReferralItem).
    /// @return next The start of the next page, or 0; from when count is 0.
    function referralItems(uint256 mid, address promoter, uint256 from, uint256 count)
        external
        view
        returns (ReferralItem[] memory items, uint256 next);

    /// @notice Forwards Settlement.previewClaim.
    /// @param user The claimant.
    /// @param items The items to preview.
    /// @param out The pay-out rails.
    /// @return results One result per item, in order.
    /// @return receipt The totals that would be paid.
    /// @return blocks The reasons the claim would revert; empty if it would succeed.
    function previewClaim(address user, ClaimItem[] calldata items, PayOut calldata out)
        external
        view
        returns (ItemResult[] memory results, Receipt memory receipt, PreviewBlock[] memory blocks);

    /// @notice The Converter's USDC in and out status for `user` and `amount`, and the USDC split of a payout.
    /// @param user The payer or recipient.
    /// @param amount The amount in the stable asset.
    /// @return The rail status (see UsdcRails).
    function usdcRails(address user, uint256 amount) external view returns (UsdcRails memory);

    /// @notice The price oracle's value of `amount` and the status of both sources.
    /// @param amount The ETH-like amount.
    /// @return The oracle readings (see OracleInfo).
    function ethPrice(uint256 amount) external view returns (OracleInfo memory);
}

/// @title ILensStake
/// @notice Lens for staking and Community Sovereign Voting (manifest name lens.stake).
/// @dev The four preview wrappers are not view and make state-changing CALLs; use them only in eth_call.
/// The unsplit Lens CALLs the staking contract's previews (Staking or StakingSplit) and decodes the result by
/// selector. LensStake CALLs StakeFund.settleAndRevert or boostSnapshot, decodes SettleSnapshot / BoostSnapshot and
/// computes the other fields from raw slots (previewQuota takes q from StakeVote.quotaOf and returns hist = 0); its
/// previewUnstake and previewQuota call classifyBallots before reading those slots.
interface ILensStake {
    /// @notice The staking contracts and parameters of this version.
    /// @return The parameters (see StakingParams).
    function stakingParams() external view returns (StakingParams memory);

    /// @notice The staked amount of `user`.
    /// @param user The account.
    /// @return The staked amount.
    function stakeOf(address user) external view returns (uint256);

    /// @notice What Staking.claimReward would pay `user`.
    /// @param user The account.
    /// @param maxClassify The most ballots to classify.
    /// @return amount0 Asset 0.
    /// @return amount1 Asset 1.
    /// @return more Whether matured ballots remain unclassified.
    /// @return held Whether settlement is still held.
    function previewClaimReward(address user, uint32 maxClassify)
        external
        returns (uint256 amount0, uint256 amount1, bool more, bool held);

    /// @notice How much `user` could unstake.
    /// @param user The account.
    /// @param maxClassify The most ballots to classify.
    /// @return The preview (see UnstakePreview).
    function previewUnstake(address user, uint32 maxClassify) external returns (UnstakePreview memory);

    /// @notice The voting allowance of `voter` for market `mid`.
    /// @dev floorAt is read by Lens from Markets.brief(mid).startTime, the same value SovereignVoting passes to
    /// Staking.
    /// @param voter The voter.
    /// @param mid The market id.
    /// @param maxClassify The most ballots to classify.
    /// @return The preview (see QuotaPreview).
    function previewQuota(address voter, uint256 mid, uint32 maxClassify) external returns (QuotaPreview memory);

    /// @notice The boosts of `user` in effect now.
    /// @param user The account.
    /// @return The preview (see BoostPreview).
    function previewBoost(address user) external returns (BoostPreview memory);

    /// @notice A page of `user`'s keys (staking periods of ballot reveal ends), in registration order.
    /// @param user The account.
    /// @param from The first index of the page.
    /// @param count The page size.
    /// @return items The keys (see KeyInfo).
    /// @return next The start of the next page, or 0 if there is none.
    function keysOf(address user, uint256 from, uint256 count)
        external
        view
        returns (KeyInfo[] memory items, uint256 next);

    /// @notice The ballot of `user` on market `mid` in Staking, with its boost window.
    /// @param user The account.
    /// @param mid The market id.
    /// @return The ballot (see BallotInfo).
    function ballotState(address user, uint256 mid) external view returns (BallotInfo memory);

    /// @notice Counts `user`'s matured ballots not yet classified, scanning at most `maxKeys` keys.
    /// @dev Returns (count, nextKey) instead of (items, next) and starts at max(fromKey, unreadyHead).
    /// @param user The account.
    /// @param fromKey The first key index to scan.
    /// @param maxKeys The most keys to scan.
    /// @return count The matured, unclassified ballots found.
    /// @return nextKey Where to continue, or 0 if the scan reached the last key.
    function classifyPending(address user, uint256 fromKey, uint256 maxKeys)
        external
        view
        returns (uint256 count, uint256 nextKey);

    /// @notice The raw release state of both dividend assets.
    /// @dev The raw assetRaw(i) fields of both assets (including the four release cursors).
    /// The four cursors are the entries reached by the last execution, not the cursors at this moment: for the current
    /// release rate the caller starts from them and scans forward with entryRaw to the last key <= per(tau) - 1 (iAct)
    /// and key <= per(tau - T30) - 1 (iFull), then applies the same Windows library (without the forward scan the rate
    /// comes out too low).
    /// @return The release state (see ReleaseInfo).
    function releaseState() external view returns (ReleaseInfo memory);

    /// @notice Forwards the stake ledger's pendingBoundaries.
    /// @return The pending count.
    function pendingBoundaries() external view returns (uint256);

    /// @notice The voting case and tally of market `mid`.
    /// @param mid The market id.
    /// @return The case (see VotingCaseInfo).
    function votingCase(uint256 mid) external view returns (VotingCaseInfo memory);

    /// @notice The vote ballot of `voter` on market `mid` in SovereignVoting.
    /// @param mid The market id.
    /// @param voter The voter.
    /// @return The ballot (see VotingBallotInfo).
    function votingBallot(uint256 mid, address voter) external view returns (VotingBallotInfo memory);

    /// @notice A page of revealed votes per option of market `mid`, Void included.
    /// @param mid The market id.
    /// @param fromOption The first option index of the page.
    /// @param count The page size.
    /// @return items The votes (see OptionVotes).
    /// @return next The start of the next page, or 0 if there is none.
    function votingVotesPage(uint256 mid, uint256 fromOption, uint256 count)
        external
        view
        returns (OptionVotes[] memory items, uint256 next);
}
