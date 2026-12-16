// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BoostKey} from "./UnrigTypes.sol";

// Shared error declarations. Error signatures are frozen across versions: errors may be added, never changed.
// Rules: (1) a name has exactly one signature system-wide (Solidity does not allow overloaded errors, and frontends use
// a single decoding table); (2) an error is declared once, at file level (the vendored FixedPointMathLib declares its
// errors inside the library), and no contract or library redeclares a name from this file (a same-named declaration
// inside a contract shadows the file-level one with only a warning); (3) errors raised only in constructors are
// declared here too.
// Errors declared outside this file: the six OpenZeppelin ERC-20 errors in base/Erc20Oz.sol, MovedToLens in
// split/StakeFund.sol, KeyWindowTooNarrow in split/StakeVote.sol, and the library-scoped errors of the vendored
// FixedPointMathLib.
// Each comment names the contracts that use the error. Parameters use ABI elementary types (enums as uint8).

// ----- Shared -----
/// @notice The market does not exist.
/// @dev Markets, Outcome, Settlement (settle and claim), SovereignVoting.
/// @param mid The market id.
error MarketNotFound(uint256 mid);
/// @notice The option index is out of range for the market.
/// @dev Markets, Outcome, SovereignVoting.
error InvalidOption();
/// @notice The amount is 0.
error ZeroAmount();
/// @notice The call would pay nothing.
/// @dev Settlement/Claims: the whole batch pays nothing; Staking: both assets are 0.
error NothingToClaim();
/// @notice The pay-in rail does not fit the asset being paid.
/// @dev PayoutLib.collect (Markets), Converter.pull.
error PayInNotAllowed();
/// @notice A protected entry point was re-entered.
/// @dev The only reentrancy-lock error; its selector 0xed3ba6a6 is hard-coded in the assembly locks.
error Reentrant();
/// @notice The amounts to mint do not fit the reservation.
/// @dev Token.releaseAndMint: the third parameter is the minter's held; Markets.applySettlement: the third parameter is
/// the market's reserved (r is the same value there).
/// @param sum The total to mint.
/// @param r The reservation released.
/// @param held The reservation held.
error ReserveMismatch(uint256 sum, uint256 r, uint256 held);
/// @notice The market's result is already locked.
/// @dev Outcome write entry points, SovereignVoting's first commit of a case (source takes enum Source).
/// @param source The source that locked it (enum Source).
error MarketLocked(uint8 source);
/// @notice The market has not reached its endTime.
/// @dev Outcome, SovereignVoting, Markets.finalizeOption. One signature system-wide, carrying only mid; frontends read
/// endTime from brief(mid).
/// @param mid The market id.
error MarketNotEnded(uint256 mid);
/// @notice The creator may not report or propose Void.
/// @dev Outcome, Markets.bindCreatorBond.
error CreatorCannotReportVoid();
/// @notice Only this version's Outcome may call.
/// @dev Markets.depositBond/bindCreatorBond, UmaAdapter.submit.
error OnlyOutcome();
/// @notice Only the owner may call.
/// @dev Token, Admin.
error NotOwner();
/// @notice An address argument is the zero address.
/// @dev Zero address in a constructor or setter, including owner and adapter (there is no ZeroOwner or ZeroAdapter).
error ZeroAddress();
/// @notice The staking period origin U0 lies past the latest time a period is computed for.
/// @dev Windows.checkPeriod (Staking constructor via StakingBase; StakeVote constructor).
error BadPeriod();
/// @notice The token does not have 18 decimals.
/// @dev Markets, Staking constructors: the token must have 18 decimals.
/// @param token The token.
error DecimalsNot18(address token);
/// @notice Two roles that must be different addresses are the same.
/// @dev Constructors: Admin (treasury != team); Staking/StakeLedger (ASSET0 != ASSET1, both != TOKEN); Token
/// (ecosystemFund != earlyRewards).
error RolesNotDistinct();

// ----- Token -----
/// @notice The caller is not a registered minter.
error NotMinter();
/// @notice The minter is registered but not yet effective.
/// @param effectiveAt When it becomes effective.
error MinterNotEffective(uint40 effectiveAt);
/// @notice The release exceeds the minter's reservation.
/// @param r The amount to release.
/// @param held The reservation held.
error ExceedsHeld(uint256 r, uint256 held);
/// @notice The address is already a registered minter.
/// @dev Same type as minterAt(uint256) and MinterRegistered.index.
/// @param index Its registry index.
error AlreadyMinter(uint256 index);
// revokePendingMinter revokes only the last entry, and only while it is not yet effective
/// @notice Only the last minter registration can be revoked.
/// @param index The index given.
/// @param count The number of registrations.
error NotLastEntry(uint256 index, uint256 count);
/// @notice The minter registration is already effective and cannot be revoked.
/// @param index The registry index.
/// @param effectiveAt When it became effective.
error MinterAlreadyEffective(uint256 index, uint40 effectiveAt);
/// @notice The minter registry is full.
error TooManyMinters();

// ----- Admin -----
/// @notice The caller is already a registered promoter.
/// @param id Its promoter id.
error AlreadyPromoter(uint32 id);
/// @notice The promoter registry is full.
error TooManyPromoters();

// ----- Markets -----
/// @notice The market is not open for buy-ins now.
/// @param mid The market id.
/// @param startTime When trading opens.
/// @param endTime When the market expires.
error MarketNotActive(uint256 mid, uint40 startTime, uint40 endTime);
/// @notice The market has reached its endTime.
/// @param mid The market id.
/// @param endTime When the market expired.
error MarketEnded(uint256 mid, uint40 endTime);
/// @notice The buy-in would take the market's total principal to the principal cap or above.
/// @param total The current total principal.
/// @param amount The buy-in amount.
error PrincipalCapacity(uint256 total, uint256 amount);
// minNet protects an exit against a same-block sandwich around it
/// @notice The exit would pay less than the caller's minimum.
/// @dev minNet = 0 skips the check.
/// @param net The net amount the exit would pay.
/// @param minNet The caller's minimum.
error NetBelowMin(uint256 net, uint256 minNet);
// The position key is (user, option, promoter index); the third parameter is the uint32 pid, not an address
// (an unregistered address would resolve to the pid = 0 key)
/// @notice The position key holds no principal.
/// @param mid The market id.
/// @param option The option index.
/// @param pid The promoter id of the key.
error NoPosition(uint256 mid, uint8 option, uint32 pid);
/// @notice The exit amount exceeds the position key's principal.
/// @param mid The market id.
/// @param option The option index.
/// @param pid The promoter id of the key.
/// @param h The amount to exit.
/// @param principal The key's principal.
error ExceedsPosition(uint256 mid, uint8 option, uint32 pid, uint256 h, uint256 principal);
/// @notice The option never had a buy-in and needs no finalization.
/// @dev finalizeOption: an option that never had a buy-in contributes 0 and needs no finalization.
/// @param mid The market id.
/// @param option The option index.
error OptionNeverUsed(uint256 mid, uint8 option);
/// @notice The option is already finalized.
/// @dev Each option is finalized once.
/// @param mid The market id.
/// @param option The option index.
error AlreadyFinalized(uint256 mid, uint8 option);
// finalizeOption before endTime reverts MarketNotEnded(mid) (the shared one-parameter error, same signature as in Outcome and SovereignVoting).
// Claiming a promoter or creator share before finalization has no error of its own: claim reverts ItemNotClaimable(index, mid, kind)
// and previewClaim reports BlockReason.ITEM_NOT_CLAIMABLE
/// @notice A payment would exceed what the market's pool holds.
/// @dev pool takes enum Pool.
/// @param mid The market id.
/// @param pool The pool (enum Pool).
error MarketPoolShort(uint256 mid, uint8 pool);
/// @notice The creator's bond is already bound to an option.
/// @param mid The market id.
error CreatorBondAlreadyBound(uint256 mid);
/// @notice The market's settlement order was already executed.
/// @param mid The market id.
error AlreadyApplied(uint256 mid);
/// @notice The debit's role is not a claim role.
/// @dev Debit.role outside 1-9.
/// @param role The role given (enum Role).
error InvalidRole(uint8 role);
/// @notice Only this version's MarketFactory may call.
error OnlyFactory();
/// @notice Only this version's Settlement may call.
error OnlySettlement();
/// @notice Only this version's claims contract may call.
error OnlyClaims();

// ----- PayoutLib (inlined into Markets, the contract that pays staking dividends, the Converter and EcosystemFund) -----
/// @notice ETH was sent to a payment that takes none.
error UnexpectedEth();
/// @notice The ETH sent differs from the amount.
/// @param sent msg.value.
/// @param amount The amount due.
error EthAmountMismatch(uint256 sent, uint256 amount);
/// @notice Markets received less than the amount.
/// @param received The amount received.
/// @param amount The amount due.
error DepositShort(uint256 received, uint256 amount);
/// @notice A token transfer or approval, or an ETH transfer, failed.
/// @param token The token; the zero address for ETH.
error TokenTransferFailed(address token);

// ----- MarketFactory -----
/// @notice New market creation is stopped.
error NewMarketsStopped();
/// @notice This version's Markets is not yet an effective minter.
/// @param effectiveAt When it becomes effective.
error VersionNotEffective(uint40 effectiveAt);
/// @notice The number of option labels is out of range.
/// @param n The number given.
error OptionCountOutOfRange(uint256 n);
/// @notice The asset index is neither STABLE nor ETHLIKE.
/// @param assetIdx The index given.
error UnsupportedAsset(uint256 assetIdx);
/// @notice The start time is before the current block time.
/// @param startTime The start time given.
/// @param nowTs block.timestamp.
error StartInPast(uint256 startTime, uint256 nowTs);
/// @notice The end time is not after the start time.
/// @param startTime The start time given.
/// @param endTime The end time given.
error InvalidTimeRange(uint256 startTime, uint256 endTime);
/// @notice The title is empty.
error EmptyTitle();
/// @notice The description is empty.
error EmptyDescription();
/// @notice An option label is empty.
/// @param k The label index.
error EmptyOptionLabel(uint256 k);
/// @notice A text field is not strict UTF-8.
/// @dev field takes enum Utf8Field.
/// @param field The field (enum Utf8Field).
/// @param index The label index for option labels, otherwise 0.
/// @param offset Byte offset of the invalid sequence.
error InvalidUtf8(uint8 field, uint256 index, uint256 offset);
/// @notice Storing a text chunk failed.
/// @param k The chunk index.
error ChunkDeployFailed(uint256 k);
/// @notice An option label collides with the reserved Void naming.
/// @dev MarketFactory: a creator option label collides with the protocol's reserved "void".
/// @param index The label index.
error ReservedOptionLabel(uint256 index);

// ----- Settlement / Claims -----
/// @notice The market is already settled.
/// @param mid The market id.
error AlreadySettled(uint256 mid);
/// @notice The market is still open or resolving.
/// @param mid The market id.
error NotSettleable(uint256 mid);
/// @notice A claim item is malformed.
/// @param index The item index.
error InvalidClaimItem(uint256 index);
/// @notice A claim item cannot be paid yet.
/// @param index The item index.
/// @param mid The market id.
/// @param kind The item kind (enum ItemKind).
error ItemNotClaimable(uint256 index, uint256 mid, uint8 kind);

// ----- Outcome -----
/// @notice The market already has a report.
error AlreadyReported();
/// @notice Only the creator may report during the creator exclusive reporting period.
error CreatorExclusivePeriod();
/// @notice The creator may not report in the Backup Reporting Period.
error CreatorCannotBackupReport();
/// @notice The creator may challenge only after having reported.
error CreatorDidNotReport();
/// @notice The reporting window has closed.
error ReportWindowClosed();
/// @notice There is no report to challenge.
error NoReportToChallenge();
/// @notice The challenge window has closed.
error ChallengeWindowClosed();
/// @notice The option is the currently reported one.
error SameOptionAsCurrent();
/// @notice It is not the Closing Challenge Period.
error NotInClosingChallengePeriod();
/// @notice No result was submitted before the Closing Challenge Period.
error NoReportBeforeClosingChallenge();
/// @notice It is not the UMA request window.
error NotInUmaWindow();
/// @notice A UMA request for this market and option was already made.
error DuplicateUmaRequest();
/// @notice The caller is not the adapter the UMA request went to.
error UnauthorizedAdapter();

// ----- UmaAdapter -----
/// @notice Only the UMA Optimistic Oracle may call.
error OnlyOracle();
/// @notice The UMA Optimistic Oracle reports no minimum bond for WETH, so WETH is not an accepted bond currency.
error UmaCurrencyUnsupported();
/// @notice msg.value differs from the required UMA bond.
/// @param required The required bond.
error BondAmountMismatch(uint256 required);

// ----- SovereignVoting -----
/// @notice The vote amount is 0.
error ZeroVote();
/// @notice It is not the commit phase of the market.
error NotInCommitPhase();
/// @notice It is not the reveal phase of the market.
error NotInRevealPhase();
/// @notice The voter has no commit on the market.
error NotCommitted();
/// @notice The vote was already revealed.
error AlreadyRevealed();
/// @notice The revealed option and salt do not match the commit hash.
error HashMismatch();

// ----- Staking / StakeLedger -----
/// @notice The unstake exceeds the unlocked part of the stake.
/// @param amount The amount to unstake.
/// @param free The unlocked part.
/// @param locked The locked part.
error InsufficientUnlocked(uint256 amount, uint256 free, uint256 locked);
/// @notice Only the vote contract may call.
error OnlyVoting();
/// @notice A first vote escrow comes outside the escrow window.
error EscrowWindow();
/// @notice The vote escrow can no longer change.
error EscrowClosed();
/// @notice The vote exceeds the voting allowance.
/// @param amount The vote amount.
/// @param quota The allowance.
error VoteQuotaExceeded(uint256 amount, uint256 quota);
/// @notice Matured ballots must be classified first (settlement is held).
error ClassifyFirst();
/// @notice A dividend payout would exceed what was credited for the asset.
/// @dev Guards the global ledger against paid-out exceeding injected (flow[i], one per asset).
/// @param i The asset index.
error RewardExceedsCredited(uint8 i);
/// @notice Only the personal-ledger Staking contract may call.
/// @dev Split layout: StakeLedger's sync, writeCut, flush, escrow and payReward accept only the Staking contract.
error OnlyStaking();
// Preview return channel: previewClaim, previewUnstake, previewQuota and previewBoost of StakingPersonal (Staking, StakingSplit)
// always revert with these errors, which carry the result; call them only via CALL. StakeFund's versions revert MovedToLens().
/// @notice Result of Staking.previewClaim.
/// @param amount0 Asset 0 claimReward would pay.
/// @param amount1 Asset 1 claimReward would pay.
/// @param more Whether matured ballots remain unclassified.
/// @param held Whether settlement is still held.
error PreviewClaim(uint256 amount0, uint256 amount1, bool more, bool held);
/// @notice Result of Staking.previewUnstake.
/// @param stake The stake.
/// @param free stake - lockedUpper, or 0.
/// @param lockedUpper The coefficients of the keys whose lock has not ended.
/// @param occupied The part of lockedUpper from keys of the current or a later staking period.
/// @param locked lockedUpper - occupied.
/// @param more Whether matured ballots remain unclassified.
/// @param held Whether settlement is still held.
error PreviewUnstake(
    uint256 stake, uint256 free, uint256 lockedUpper, uint256 occupied, uint256 locked, bool more, bool held
);
/// @notice Result of Staking.previewQuota.
/// @param q The allowance.
/// @param hist The historical stake balance the allowance is based on.
/// @param stake The stake.
/// @param used Votes locked by the voter's other ballots.
/// @param prev This market's current escrow.
/// @param more Whether matured ballots remain unclassified.
/// @param held Whether settlement is still held.
error PreviewQuota(uint256 q, uint256 hist, uint256 stake, uint256 used, uint256 prev, bool more, bool held);
/// @notice Result of Staking.previewBoost.
/// @param keys The boosted keys (see BoostKey).
/// @param held Whether settlement is held.
/// @param stopAt lastAt after settlement.
/// @param totalWeight The sum of the keys' boosts.
/// @param poolOwed0 Clipped-boost dividends of asset 0, raw value scaled by P.
/// @param poolOwed1 Clipped-boost dividends of asset 1, raw value scaled by P.
error PreviewBoost(
    BoostKey[] keys, bool held, uint40 stopAt, uint256 totalWeight, uint256 poolOwed0, uint256 poolOwed1
);

// ----- PriceOracle -----
/// @notice Too little gas is left to forward the full call gas to a price source.
error OracleGasShort();
/// @notice The TWAP window is 0.
/// @dev Constructor: TWAP_WINDOW == 0.
error WindowZero();
/// @notice The maximum staleness is 0.
/// @dev Constructor: MAX_STALENESS == 0.
error StalenessZero();
/// @notice The ETH token is not in the pool.
/// @dev Constructor: POOL_ETH_TOKEN is not in the pool.
error PoolLacksEthToken();

// ----- Converter -----
/// @notice The PSM does not match the constructor parameters.
/// @dev PSM build constructor: PSM.gem(), dai() or to18ConversionFactor() does not match the parameters.
error PsmMismatch();
/// @notice A token's decimals are outside the supported range.
/// @dev Converter and PriceOracle constructors: decimals outside the supported range (distinct from DecimalsNot18).
/// @param decimals The decimals.
error DecimalsUnsupported(uint8 decimals);
/// @notice Only this version's Markets may call.
error OnlyMarkets();
/// @notice Only Markets or the staking contract may call.
error OnlyHolder();
/// @notice Only the WETH contract may send ETH here.
error OnlyWeth();
/// @notice The amount is not a whole number of USDC units.
/// @param amount The amount in the stable asset.
error NotWholeUsdcUnits(uint256 amount);
/// @notice The PSM sell side is halted.
error PsmSellHalted();
/// @notice The PSM sell side charges a fee.
/// @param tin The PSM sell fee.
error PsmSellFee(uint256 tin);
/// @notice The PSM holds too little of the stable asset.
/// @param need The amount needed.
/// @param have The amount it holds.
error PsmDaiShort(uint256 need, uint256 have);
/// @notice The PSM buy side is halted.
error PsmBuyHalted();
/// @notice The PSM buy side charges a fee.
/// @param tout The PSM buy fee.
error PsmBuyFee(uint256 tout);
/// @notice The PSM pocket's USDC balance or allowance is short.
/// @param need The USDC needed.
/// @param have The pocket's USDC balance if that is short, otherwise its allowance.
error PsmUsdcShort(uint256 need, uint256 have);
/// @notice Converter holds less than the payout.
/// @param need The payout.
/// @param have What Converter holds.
error NotHeld(uint256 need, uint256 have);
/// @notice Balances after a conversion are not as expected.
error ConversionMismatch();
/// @notice The ETH recipient is the WETH contract or Converter itself.
/// @param to The recipient.
error InvalidEthRecipient(address to);
/// @notice The ETH recipient rejected the transfer.
/// @param to The recipient.
error EthRejected(address to);
/// @notice The ETH transfer ran out of gas.
/// @param to The recipient.
error EthRecipientOutOfGas(address to);

// ----- Lens -----
/// @notice A wrapped preview returned normally instead of reverting with its result.
error PreviewNotReverted();

// ----- Split layout: payloads of StakeFund.settleAndRevert / boostSnapshot -----
//
// These two errors are the data payloads of the compute-then-revert path: StakeFund reverts with them; LensStake
// checks the selector, re-raises any other revert data, and reads the fields by word position (_snapshot, _boostSnap).
// Both sides import this one declaration. The selector depends only on the name and the parameter types, so a change
// to the fields or their order here must be matched by the word positions in LensStake in the same edit.
/// @notice Payload of StakeFund.settleAndRevert: an account's state after settlement.
/// @param stake The stake.
/// @param lastAt Settled up to this time.
/// @param owed0 Owed asset 0.
/// @param owed1 Owed asset 1.
/// @param pool0 Clipped-boost dividends of asset 0, raw value scaled by P.
/// @param pool1 Clipped-boost dividends of asset 1, raw value scaled by P.
/// @param keyTail Number of keys.
/// @param unreadyHead First key not fully classified.
/// @param nCkpt Number of stake checkpoints.
/// @param more Whether matured ballots remain unclassified.
/// @param held Whether settlement is still held.
error SettleSnapshot(
    uint96 stake,
    uint40 lastAt,
    uint256 owed0,
    uint256 owed1,
    uint256 pool0,
    uint256 pool1,
    uint32 keyTail,
    uint32 unreadyHead,
    uint32 nCkpt,
    bool more,
    bool held
);
/// @notice Payload of StakeFund.boostSnapshot.
/// @param held Whether settlement is held.
/// @param stopAt lastAt after settlement.
/// @param pool0 Clipped-boost dividends of asset 0, raw value scaled by P.
/// @param pool1 Clipped-boost dividends of asset 1, raw value scaled by P.
error BoostSnapshot(bool held, uint40 stopAt, uint256 pool0, uint256 pool1);

// ----- Early Rewards and Ecosystem Fund -----
/// @notice Only the EarlyRewards contract may call.
/// @dev Token.mintEarlyRewards: caller is not earlyRewards().
error NotEarlyRewards();
/// @notice The Early Rewards mint would pass EARLY_REWARDS_CAP.
/// @dev Token.mintEarlyRewards: would pass 5 billion.
/// @param amount The amount to mint.
/// @param remaining What is left under the cap.
error EarlyRewardsCapExceeded(uint256 amount, uint256 remaining);
/// @notice Only the operator may call.
/// @dev EcosystemFund: caller is not OPERATOR.
error NotOperator();
/// @notice The amount exceeds the released, available $UNRIG.
/// @dev EcosystemFund: $UNRIG beyond what has been released.
/// @param amount The amount.
/// @param available available().
error ExceedsReleased(uint256 amount, uint256 available);
/// @notice The sweep exceeds the $UNRIG surplus.
/// @dev EcosystemFund: sweep of $UNRIG beyond the surplus.
/// @param amount The amount.
/// @param surplus surplus().
error ExceedsSurplus(uint256 amount, uint256 surplus);
