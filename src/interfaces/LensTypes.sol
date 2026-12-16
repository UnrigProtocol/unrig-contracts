// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BoostKey} from "./UnrigTypes.sol";

// Return structs of Lens, fixed across versions. After the first deployment field types and order never change (parameter names may);
// new fields can only be added through new functions.
// Enum fields are uint8 (values in UnrigTypes.sol); amounts and weights are uint256; timestamps are uint40.
// The first version's execution contracts may return the same types directly from their views (saves bytecode); if a later version's execution views change their return types, Lens converts.

// ----- lens (entry) -----
/// @notice Admin's fixed addresses, returned by Lens adminInfo.
struct AdminInfo {
    address owner;
    address treasury;
    address team;
    address umaAdapter; // the single UMA adapter fixed at deployment (immutable, never changes)
}

/// @notice Supply and ledger figures of the Token, returned by Lens tokenInfo.
struct TokenInfo {
    uint256 totalSupply;
    uint256 minted;
    uint256 totalHeld;
    uint256 available;
    uint256 minterCount;
    uint256 heldByThisVersion;
    uint256 regDelay;
}

/// @notice One entry of the Token's minter registry, returned by Lens mintersPage.
struct MinterInfo {
    uint256 index;
    address minter;
    uint40 effectiveAt;
    bool effective;
    uint256 held;
}

/// @notice One row of Lens marketStatusPage: a market's basic facts, resolution, phase and settlement mode.
struct MarketStatus {
    uint256 mid;
    address creator;
    address asset;
    uint8 n;
    uint40 startTime;
    uint40 endTime;
    uint40 createdAt;
    // mirrors Outcome.resolution: status, result, source, lockAt
    uint8 status;
    uint8 result;
    uint8 source;
    uint40 lockAt;
    // mirrors ph and nextAt of Outcome.phase: phase, nextBoundaryAt
    uint8 phase;
    uint40 nextBoundaryAt;
    uint8 settledMode; // mode of Settlement.record (0 = not settled)
}

/// @notice The phase of a market and its local reporting state, returned by Lens phase.
/// @dev Converted from the Outcome.phase tuple: phase = ph, nextBoundaryAt = nextAt, reportedOption = option;
/// E = market expiry time (0 before the market ends).
struct PhaseInfo {
    uint8 phase;
    uint40 nextBoundaryAt;
    bool contested;
    bool hasReport;
    bool creatorReported;
    uint8 reportedOption;
    uint40 deadlineAt;
    uint40 E;
}

/// @notice The local reporting state of a market, returned by Outcome.localView and Lens localReport.
struct LocalInfo {
    address reporter;
    uint8 option;
    bool hasReport;
    bool contested;
    bool creatorReported;
    uint40 deadlineAt;
}

/// @notice One UMA request of a market, returned by Lens umaRequests.
struct UmaRequestInfo {
    uint8 option;
    address adapter;
    uint8 state;
    uint40 arrivalAt;
    bytes32 assertionId;
}

// ----- lens.markets -----
/// @notice A market as a whole, returned by Markets.marketView and Lens market.
struct MarketInfo {
    uint256 mid;
    address creator;
    address asset;
    uint8 assetIdx;
    uint8 n;
    uint40 startTime;
    uint40 endTime;
    uint40 createdAt;
    bytes32 textHash;
    uint32 textLength;
    uint8 chunkCount;
    uint256 totalPrincipal;
    uint256 penaltyPool;
    uint256 bondEntries;
    bool creatorBondBound;
    uint8 creatorBondOption;
    uint256 reserved;
    uint256 penaltyReserved;
    bool applied;
    // pool accounting: optionPoolPaid = paid from the option pools (Markets optionPoolPaid), bondPaid = paid from the bond pool,
    // unrigIn / unrigPaid = $UNRIG received / paid
    uint256 optionPoolPaid;
    uint256 bondPaid;
    uint256 unrigIn;
    uint256 unrigPaid;
    // Market-level pricing state; M, G, tG are the values synced to min(now, endTime) at the time of the Lens call.
    uint256 M;
    uint256 G;
    uint40 tG;
    // market-wide frozen weight of exited positions: efroz (all funds), efrozP (only promoter-tagged funds)
    uint256 efroz;
    uint256 efrozP;
    // Referral denominator and numerator, computed by Markets: promoDen = dTotal + efroz, promoNum = pprom + efrozP
    uint256 promoDen;
    uint256 promoNum;
    // finalizedReady = (finalizedCount == usedCount) is the only completion criterion;
    // the two counts only let frontends show "k options still to finalize", not a criterion
    uint8 usedCount;
    uint8 finalizedCount;
    bool finalizedReady;
}

/// @notice One option of a market, returned by Markets.optionView and Lens optionsPage.
/// @dev Fields with suffix p count only promoter-tagged funds; `used` = the option has had a buy-in (decides whether it
/// must be finalized), `finalized` = finalized. After finalization T has been advanced to endTime and is the final
/// value; no separate Tend is stored. Frozen weight of exited positions is kept at market level (efroz / efrozP), not
/// per option. T, tI, GI are the values synced to min(now, endTime) (Lens and execution use the same sync).
struct OptionInfo {
    uint8 option;
    uint256 W;
    uint256 Wp;
    uint256 T;
    uint40 tI;
    uint256 GI;
    uint256 D;
    uint256 Dp;
    uint256 bucket;
    bool used;
    bool finalized;
    uint256 profitWeightTotal; // = W*T - D (T is final after finalization); on the winning option this is the denominator of WP Ch.2
    uint256 promoWeightTotal; // = Wp*T - Dp; this option's contribution to promoNum (frozen weight is counted at market level; WP Ch.7)
}

/// @notice One position key of a user, returned by Markets.positionView and Lens positionsByKeys.
/// @dev The position key is (user, option, pid); several buy-ins by the same user on the same option with the same
/// promoter attribution merge into one key by weighted-average snapshot (P and D are stored as integers, no rounding
/// loss). `pid` is the number exit and claim take; frontends get it from this list and users need not know it.
/// `promoter` = ADMIN.promoterAt(pid), display only (0 when pid = 0)
struct PositionInfo {
    uint8 option;
    uint32 pid;
    address promoter;
    uint256 P;
    uint256 D;
    bool claimed;
    uint256 res; // current $UNRIG reservation of this position key
    uint256 profitWeight; // = P*T - D (T is final after finalization); pays only on the winning option
}

/// @notice A position key (option, pid) passed to Lens positionsByKeys.
/// @dev Input key of positionsByKeys: option = option number, pid = promoter id. There is no on-chain key table (key
/// lists come from events, amounts from state): the keys a user holds in a market are collected by frontends and
/// indexers from BoughtIn / Exit events, and amounts are always read back from state by key. A per-user key table would
/// add a cold storage write of about 22k gas for every new key just to save frontends one event aggregation.
struct PositionKey {
    uint8 option;
    uint32 pid;
}

/// @notice A promoter's referral account on one option, returned by Markets.promoterOption and Lens
/// promoterOptionsPage.
/// @dev Referral record, key = (pid, option); weight = Wr*T_i(end) - Sr + Er (WP Ch.7)
struct PromoterOptionInfo {
    uint8 option;
    uint32 pid;
    address promoter;
    uint256 Wr;
    uint256 Sr;
    uint256 Er;
    bool claimed;
    uint256 weight;
}

// `claimed` in the two structs above is filled by Lens, not by Markets.
// All claim bits live in Settlement (claimed[mid][user] bits 1 / 2 / 4, positionClaimed[mid][user][pid],
// refClaimed[mid][pid]); the reserved rsv0 bits of Markets' Pos and Promo are always 0 and have no other use.
// So IMarkets.positionView / promoterOption return claimed = false; Lens positionsByKeys and
// promoterOptionsPage forward to Markets and then staticcall Settlement to fill the bit (Lens stays stateless
// and read-only). Per item:
//   PositionInfo.claimed        = Settlement.positionClaimedOf(mid, user, pid)
//                                 (for pid == 0 it equals claimedOf(mid, user) & 1, see ISettlement.sol)
//   PromoterOptionInfo.claimed  = (Settlement.referralClaimedOf(mid, pid) >> option) & 1
// Lens has no single-key positionView forward: pass a keys array of length 1 to positionsByKeys.
// The bit is kept because frontends need it: showing false would make users who already claimed send the transaction
// again and be rejected with ALREADY_CLAIMED, wasting gas.
/// @notice Both weight sets of a market, returned by Markets.weightView and Lens weights.
/// @dev Both weight sets in one view (profit side WP Ch.1, "1.1 Risk Duration Integral (T_acc)",
/// WP Ch.2, WP Ch.6, "Distribution"; referral side WP Ch.7)
struct WeightInfo {
    uint8 n;
    uint8 winner;
    bool settled;
    /// finalizedReady = (finalizedCount == usedCount) is the only completion signal;
    /// the two counts only let frontends show "k options still to finalize; anyone can do it"
    uint8 usedCount;
    uint8 finalizedCount;
    bool finalizedReady;
    /// Winner weight total = W_w*T_w(end) - D_w (WP Ch.1, "1.1 Risk Duration Integral (T_acc)", WP Ch.2); when it is 0
    /// on a winning option with principal, settlement sends the distributable profit to the Protocol Treasury and mints
    /// no $UNRIG (the reservation is released in full). It is the same number as `UnrigTypes.SettleInputs.wWeight` and
    /// `SettleRecord.Gw`: one Markets expression read under three names, not three independent quantities
    uint256 winnerWeight;
    /// Referral denominator = sum of option final weights + frozen weight of exits = sum_i (W_i*T_i(end) - D_i) + efroz
    /// (WP Ch.7); an exact per-option sum at finalization, not an integral closed form. Numerator on the same basis:
    /// sum_i (Wp_i*T_i(end) - Dp_i) + efrozP (the creator reduction of WP Ch.7)
    uint256 promoDen;
    uint256 promoNum;
}

/// @notice The bond-pool summary of a market for one user, returned by Markets.bondHead and Lens bondPage.
struct BondHead {
    uint256 bondEntries;
    uint256 userBondTotal;
    bool creatorBondBound;
    uint8 creatorBondOption;
}

/// @notice The bonds on one option of a market and one user's share, returned by Markets.bondOption and Lens bondPage.
struct BondOptionInfo {
    uint8 option;
    uint256 bondShares;
    uint256 userBondShares;
}

/// @notice A market's settlement record, returned by Lens settlementRecord.
/// @dev Converted from Settlement.record's (SettleRecord r, bool settled, uint8 status): settled as is, result = r.w,
/// the other fields carried over with the same names and in the same order as r (computed values when locked but not
/// yet settled; status is not in this struct, Lens resolution gives it).
struct SettlementRecordInfo {
    bool settled;
    uint8 mode;
    uint8 result;
    uint8 source;
    uint40 lockAt;
    uint256 Hu;
    uint256 uB;
    uint256 Gw;
    uint256 uC;
    uint256 D;
    uint256 Hf;
    uint256 cF;
}

// Notes:
// 1. `Gw` is the winner weight total = W_w*Tend_w - D_w (WP Ch.2),
//    the same number as `WeightInfo.winnerWeight` and `SettleInputs.wWeight`.
// 2. `cF`, `uC` are the creator's gross protocol fee and $UNRIG (floor(fee*40%), floor(mint*10%)), not net:
//    the referral reductions Rf = Hf*promoNum / promoDen and Ru = Hu*promoNum / promoDen (rounded up) have a denominator that is
//    final only when finalizedReady, so the net amount cannot be computed at settlement. To show the net amount, compute it from
//    promoDen / promoNum of weights(mid): when `finalizedReady` is true, creatorFee = cF - Rf, creatorUnrig = uC - Ru;
//    in a market with `hasPromo == false` the creator gets the full cF, uC (WP Ch.3, WP Ch.7).
// 3. Void and governance failure leave all amount fields 0; ZERO_WINNER sets only cF and Hf.
/// @notice Everything one user is entitled to in a market, returned by Settlement.entitlementOf and Lens
/// claimBreakdown.
/// @dev = Settlement.entitlementOf; amounts are given regardless of the claimed bits.
/// bondPart is what the BOND item pays (BOND_HOLDER share); creatorBondPart is what the CREATOR_BOND item pays
struct Entitlement {
    uint8 mode;
    uint256 principalPart;
    uint256 profitPart;
    uint256 unrigPart;
    uint256 refund;
    uint256 bondPart;
    uint256 creatorBondPart;
    uint256 creatorFee;
    uint256 creatorUnrig;
    uint8 claimedBits;
}

/// @notice One option of a promoter's referral claim, returned by Settlement.referralItems and Lens referralItems.
/// @dev Defined only here in the whole system; Settlement.referralItems and Lens use the same type
struct ReferralItem {
    uint8 option;
    uint256 fee;
    uint256 unrig;
    bool claimed;
}

/// @notice The Converter's USDC rail status for one user and amount, returned by Lens usdcRails.
struct UsdcRails {
    uint8 inStatus;
    uint8 outStatus;
    uint256 usdcOut;
    uint256 stableDust;
}

/// @notice The price oracle's readings, returned by Lens ethPrice.
/// @dev Same order as PriceOracle.sourceStatus: usd = ethUsdValue(amount); the two statuses are enum SourceStatus
struct OracleInfo {
    uint256 usd;
    uint8 uniStatus;
    uint8 clStatus;
    uint256 uniPrice;
    uint256 clPrice;
}

// ----- lens.stake -----
/// @notice The staking contracts and parameters of a version, returned by Lens stakingParams.
struct StakingParams {
    address staking;
    address stakeLedger;
    address voting;
    address token;
    address asset0;
    address asset1;
    address converter;
    uint256 origin;
    uint32 minterIndex;
}

/// @notice What a user could unstake, returned by Lens previewUnstake.
struct UnstakePreview {
    uint256 stake;
    uint256 free;
    uint256 lockedUpper;
    uint256 occupied;
    uint256 locked;
    bool more;
    bool held;
}

/// @notice A voter's voting allowance for one market, returned by Lens previewQuota.
struct QuotaPreview {
    uint256 q;
    uint256 hist;
    uint256 stake;
    uint256 used;
    uint256 prev;
    bool more;
    bool held;
}

/// @notice A user's boosts in effect now, returned by Lens previewBoost.
struct BoostPreview {
    BoostKey[] keys;
    bool held;
    uint40 stopAt;
    uint256 totalWeight;
    uint256 poolOwed0;
    uint256 poolOwed1;
}

/// @notice One key (staking period of ballot reveal ends) of a user, returned by Lens keysOf.
struct KeyInfo {
    uint32 g;
    uint256 c;
    uint256 W;
    uint256 X;
    bool ready;
    uint40 lockEnd;
}

/// @notice A user's ballot in Staking with its boost and lock windows, returned by Lens ballotState.
struct BallotInfo {
    uint256 amount;
    uint8 state;
    uint40 R;
    uint40 boostStart;
    uint40 boostEnd;
    uint40 lockEnd;
}

/// @notice The raw release state of one dividend asset, part of ReleaseInfo.
/// @dev Raw fields of Staking's (StakeLedger's when split) assetRaw(i); nInj, nRec = number of injection / recycle
/// entries; the last four are the asset's four release cursors (injection and recycle, each iAct and iFull), from which
/// callers compute the current release rate with the same Windows library.
struct AssetRelease {
    address asset;
    uint256 aCut;
    uint256 carry;
    uint256 relCut;
    uint256 injected;
    uint256 paidOut;
    uint32 nInj;
    uint32 nRec;
    uint32 injIAct;
    uint32 injIFull;
    uint32 recIAct;
    uint32 recIFull;
}

/// @notice The raw release state of both dividend assets, returned by Lens releaseState.
struct ReleaseInfo {
    AssetRelease a0;
    AssetRelease a1;
}

/// @notice A market's voting case and tally, returned by Lens votingCase.
struct VotingCaseInfo {
    uint40 E;
    uint8 n;
    uint40 startTime;
    bool opened;
    uint32 g;
    uint256 topVotes;
    bool tie;
    uint8 leader;
    uint256 committed;
    uint256 revealed;
    // verdictOf: failed, winner; meaningful only once block.timestamp >= E + 168 hours
    bool failed;
    uint8 winner;
}

/// @notice A voter's ballot in SovereignVoting, returned by Lens votingBallot.
struct VotingBallotInfo {
    uint256 amount;
    bool revealed;
    uint8 option;
    bytes32 commitHash;
}

/// @notice Revealed votes on one option, returned by Lens votingVotesPage.
struct OptionVotes {
    uint8 option;
    uint256 votes;
}
