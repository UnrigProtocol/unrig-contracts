// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

// Single definition point for the cross-contract structs and enums other than the Lens structs, which are in
// LensTypes.sol (some execution-contract views return those directly). Contracts import them from these two files
// and never redeclare them.
// Enums are encoded as uint8 starting at 0 and are append-only once deployed (existing values never change);
// each enum's comment lists its values.
// Enum fields inside cross-contract structs are typed uint8, so an out-of-range value reaches the executing code
// and is rejected with a named error. Timestamps are uint40; amounts and weights are uint256 unless the struct
// mirrors a narrower stored field.

// ----- Source constants -----
// WP Ch.3: 50 USDC creation fee, paid immediately to the Protocol Treasury; bond asset = STABLE, 18 decimals
uint256 constant CREATE_FEE = 50e18;
// Every bond is 100 USDC (creator, backup reporter, challenger, Closing Challenge Period):
//   WP Ch.3;
//   WP Ch.4, "Backup Reporting Period (12 – 108 hours)";
//   WP Ch.4, "Closing Challenge Period (108 – 120 hours)".
uint256 constant BOND = 100e18;

/// @notice The single definition of "this minter registration is effective".
/// @dev An all-zero value (no such entry, including an out-of-range read) means not effective.
/// Used by Token, Staking and Lens; MarketFactory reads it through Token.minterStatus.
/// @param effectiveAt The registration's effective time.
/// @return True once block.timestamp has reached a nonzero effectiveAt.
function minterEffective(uint40 effectiveAt) view returns (bool) {
    return effectiveAt != 0 && block.timestamp >= effectiveAt;
}

// ----- Manifest names (left-aligned ASCII, zero-padded on the right; append-only, meanings never change) -----
bytes32 constant NAME_TOKEN = "token";
bytes32 constant NAME_ADMIN = "admin";
bytes32 constant NAME_MARKETS = "markets";
bytes32 constant NAME_FACTORY = "factory";
bytes32 constant NAME_SETTLEMENT = "settlement";
bytes32 constant NAME_CLAIMS = "claims"; // the Settlement address
bytes32 constant NAME_OUTCOME = "outcome";
bytes32 constant NAME_VOTING = "voting";
bytes32 constant NAME_STAKING = "staking";
bytes32 constant NAME_STAKE_LEDGER = "stakeLedger"; // = staking when not split
bytes32 constant NAME_ORACLE = "oracle";
bytes32 constant NAME_CONVERTER = "converter";
// the single UMA adapter, fixed at deployment; Admin.umaAdapter() returns the same address
bytes32 constant NAME_UMA_ADAPTER0 = "umaAdapter0";
bytes32 constant NAME_LENS = "lens"; // the entry Lens itself
bytes32 constant NAME_LENS_MARKETS = "lens.markets"; // = lens when not split
bytes32 constant NAME_LENS_STAKE = "lens.stake"; // = lens when not split
bytes32 constant NAME_EARLY_REWARDS = "earlyRewards"; // EarlyRewards, deployed once with the Token
bytes32 constant NAME_ECOSYSTEM_FUND = "ecosystemFund"; // EcosystemFund, deployed once with the Token

// ----- Enums -----
/// @notice Resolution status of a market (Outcome.resolution).
/// @dev Outcome predicate: 0 none, 1 open for trading, 2 resolving, 3 locked (an option or Void), 4 governance failure
enum Status {
    NONE,
    OPEN,
    RESOLVING,
    LOCKED,
    GOV_FAILED
}
/// @notice Where a market's result came from.
/// @dev Result source: 0 none, 1 local reporting, 2 UMA, 3 Community Sovereign Voting
enum Source {
    NONE,
    LOCAL,
    UMA,
    VOTE
}
/// @notice State of one UMA request (Outcome.umaRequest).
/// @dev UMA request state: 0 never requested, 1 pending, 2 locked, 3 rejected (asserted false), 4 late,
/// 5 ignored because another path already locked the market.
/// "Never requested" has its own code and does not share an encoding with "pending".
/// Append-only; never reorder.
enum UmaState {
    NONE,
    PENDING,
    LOCKED,
    REJECTED,
    LATE,
    IGNORED_LOCKED
}
/// @notice Phase of a market (Outcome.phase).
/// @dev Phase value ph of Outcome.phase (by nowTs - E, in hours; each interval is [from, to)):
/// 0 none, 1 not started (block.timestamp < startTime), 2 trading (< endTime), 3 creator exclusive [0h, 12h),
/// 4 backup [12h, 48h), 5 backup + UMA [48h, 108h), 6 Closing Challenge Period + UMA [108h, 120h),
/// 7 commit [120h, 144h), 8 reveal [144h, 168h).
/// The Closing Challenge Period is [108h, 120h); closingChallenge is accepted only in phase 6
/// (WP Ch.4, "Closing Challenge Period (108 – 120 hours)",
/// WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)", WP Ch.4, "Timeline Overview"),
/// and only if a result was submitted before 108h (hasReport is true); phase 6 alone does not mean a closing challenge
/// is accepted.
/// 9 locked, 10 governance failure (both come from the resolution and are checked before 1 and 2)
enum Phase {
    NONE,
    NOT_STARTED,
    TRADING,
    CREATOR_EXCLUSIVE,
    BACKUP,
    BACKUP_UMA,
    CLOSING_CHALLENGE_UMA,
    COMMIT,
    REVEAL,
    LOCKED,
    GOV_FAILED
}
/// @notice Whether Community Sovereign Voting commits are open for a market (Outcome.commitGate).
/// @dev commitGate reason code: 0 open, 1 not found, 2 not ended, 3 not in commit phase, 4 locked
enum CommitGateCode {
    OPEN,
    NOT_FOUND,
    NOT_ENDED,
    NOT_IN_COMMIT_PHASE,
    LOCKED
}
/// @notice How a payer pays into Markets.
/// @dev Pay-in rail (member names are not part of the ABI): 0 STABLE paid directly, 1 USDC via Converter, 2 ETH-like
enum PayIn {
    STABLE,
    USDC,
    ETH
}
/// @notice Why funds left a market (Markets Paid.role, Debit.role).
/// @dev Payee role of the Paid event and of debits: 0 EXITER 1 TRADER 2 REFUND 3 BOND_HOLDER
/// 4 CREATOR_BOND 5 CREATOR 6 PROMOTER 7 TRADER_UNRIG 8 CREATOR_UNRIG 9 PROMOTER_UNRIG 10 STAKING 11 TREASURY
/// 12 TEAM 13 ZERO_WINNER_REST 14 BOND_FORFEIT 15 CREATOR_BOND_FORFEIT 16 CREATE_FEE (the 50 USDC sent to the treasury
/// at market creation, emitted by Markets).
/// TEAM (12) is used only by the $UNRIG mint (the Founding Team's 5%); the protocol fee has no team share, so no Paid
/// event carries it. A Debit accepts only 1-9; Markets reverts InvalidRole(uint8) for any other role.
/// Integer-division remainders stay in the pool and are not minted; there is no dust role.
enum Role {
    EXITER,
    TRADER,
    REFUND,
    BOND_HOLDER,
    CREATOR_BOND,
    CREATOR,
    PROMOTER,
    TRADER_UNRIG,
    CREATOR_UNRIG,
    PROMOTER_UNRIG,
    STAKING,
    TREASURY,
    TEAM,
    ZERO_WINNER_REST,
    BOND_FORFEIT,
    CREATOR_BOND_FORFEIT,
    CREATE_FEE
}
/// @notice The per-market pools.
/// @dev Per-market pools: 0 option pools (OPTION), 1 bond pool, 2 $UNRIG pool
enum Pool {
    OPTION,
    BOND,
    UNRIG
}
/// @notice Settlement mode of a market.
/// @dev Settlement mode: 0 unsettled, 1 option won, 2 zero winners, 3 Void, 4 governance failure
enum Mode {
    NONE,
    OPTION,
    ZERO_WINNER,
    VOID,
    GOV_FAIL
}
/// @notice Kind of a claim item.
/// @dev Claim item kind (values of ClaimItem.kind; the field is uint8): 0 POSITION 1 BOND 2 CREATOR_FEE 3 REFERRAL
/// 4 CREATOR_BOND; BOND pays only the BOND_HOLDER share (backup report, challenge and closing-challenge bonds);
/// CREATOR_BOND pays only the creator's bond share. Settlement reverts InvalidClaimItem(index) for kind >= 5
enum ItemKind {
    POSITION,
    BOND,
    CREATOR_FEE,
    REFERRAL,
    CREATOR_BOND
}
/// @notice Result of one claim item.
/// @dev Per-item result (values of ItemResult.status): 0 PAID 1 ALREADY_CLAIMED 2 NOTHING_OWED 3 NOT_READY
/// NOTHING_OWED means nothing is owed; NOT_READY means something is owed but cannot be claimed until the
/// market's options are finalized.
/// claim never returns NOT_READY (it reverts with ItemNotClaimable in Settlement._claimItem); the value appears only in
/// previewClaim's per-item results.
enum ItemStatus {
    PAID,
    ALREADY_CLAIMED,
    NOTHING_OWED,
    NOT_READY
}
/// @notice Why previewClaim reports that claim would revert.
/// @dev Claim-preview block reason (values of PreviewBlock.reason): 0 NONE
/// 1 ITEM_NOT_CLAIMABLE 2 NOTHING_TO_CLAIM 3 USDC_RAIL 4 MARKET_NOT_FOUND 5 INVALID_ITEM
/// Values are frozen from the first deployment on; after that only appending is allowed.
enum BlockReason {
    NONE,
    ITEM_NOT_CLAIMABLE,
    NOTHING_TO_CLAIM,
    USDC_RAIL,
    MARKET_NOT_FOUND,
    INVALID_ITEM
}
/// @notice Kind of claim input read by Markets.claimInputs.
/// @dev Fetch kind of Markets.claimInputs (internal to a version, not frozen): 0 POSITION_WIN 1 REFUND 2 BOND 3 CREATOR
/// 4 REFERRAL; separate from ItemKind because one position item reads the position (posPrincipal, posWeight) on a win
/// and only netOwed on a refund. For kind >= 5 every field outside Mkt slot 0 reads 0; no revert
enum InputKind {
    POSITION_WIN,
    REFUND,
    BOND,
    CREATOR,
    REFERRAL
}
/// @notice Status of one price source of PriceOracle.
/// @dev Price source status: 0 OK 1 CALL_FAILED 2 BAD_RETURN 3 NON_POSITIVE 4 INCOMPLETE_ROUND 5 STALE 6 OUT_OF_RANGE
enum SourceStatus {
    OK,
    CALL_FAILED,
    BAD_RETURN,
    NON_POSITIVE,
    INCOMPLETE_ROUND,
    STALE,
    OUT_OF_RANGE
}
/// @notice First failing check of a buy-in or exit quote.
/// @dev Quote reason code (first return value of Markets.quoteBuyIn / quoteExit and the Lens functions of the same
/// names):
/// 0 OK 1 MARKET_NOT_FOUND 2 NOT_ACTIVE 3 INVALID_OPTION 4 ZERO_AMOUNT 5 CAPACITY
/// 6 NO_POSITION 7 EXCEEDS_POSITION 8 MARKET_ENDED. The first failing check is reported, in the order of the write
/// entry point's errors:
/// quoteBuyIn 1 -> 2 -> 3 -> 4 -> 5; quoteExit 1 -> 8 -> 3 -> 6 -> 4 -> 7.
/// Values are frozen from the first deployment on; after that only appending is allowed.
enum QuoteCode {
    OK,
    MARKET_NOT_FOUND,
    NOT_ACTIVE,
    INVALID_OPTION,
    ZERO_AMOUNT,
    CAPACITY,
    NO_POSITION,
    EXCEEDS_POSITION,
    MARKET_ENDED
}
/// @notice Status of the Converter's USDC rail.
/// @dev USDC rail status
enum Rail {
    OK,
    NOT_WHOLE_UNITS,
    PSM_SELL_HALTED,
    PSM_SELL_FEE,
    PSM_DAI_SHORT,
    PSM_BUY_HALTED,
    PSM_BUY_FEE,
    PSM_USDC_SHORT,
    USDC_PAUSED,
    PAYER_FROZEN,
    RECIPIENT_FROZEN,
    CONVERTER_FROZEN,
    PSM_FROZEN,
    POCKET_FROZEN,
    ALLOWANCE_SHORT,
    BALANCE_SHORT,
    PROBE_UNAVAILABLE
}
/// @notice Class of a ballot in Staking.
/// @dev Ballot state: 0 none, 1 open (not yet classified), 2 voted correctly, 3 voted incorrectly, 4 exempt, 5
/// withdrawn
enum BallotState {
    NONE,
    OPEN,
    WIN,
    LOSS,
    EXEMPT,
    FREE
}
/// @notice Why dividends were recycled (RewardRecycled.kind).
/// @dev RewardRecycled.kind: 0 re-injection at the end of a losing ballot's lock, 1 release while nobody is staked, 2
/// clipped boost
enum RecycleKind {
    LOSS_END,
    IDLE_RELEASE,
    CLIPPED_BOOST
}
/// @notice Result of one revealFor item.
/// @dev Per-item result of revealFor and RevealSkipped.reason
enum RevealStatus {
    OK,
    NOT_COMMITTED,
    ALREADY_REVEALED,
    INVALID_OPTION,
    HASH_MISMATCH
}
/// @notice Which text field failed UTF-8 validation (InvalidUtf8.field).
/// @dev InvalidUtf8.field
enum Utf8Field {
    TITLE,
    DESCRIPTION,
    OPTION_LABEL
}

// ----- Funds in and out -----
/// @notice How a payout is delivered.
/// @dev Pay-out rail: convertStable = the stable leg is converted to USDC via Converter; convertEth = the ETH-like leg
/// is unwrapped to native ETH
struct PayOut {
    bool convertStable;
    bool convertEth;
}

// ----- Market display metadata -----
/// @notice Display metadata of a new market.
/// @dev Display-only data passed to MarketFactory.createMarket and emitted unchanged in MarketMetadata.
/// Not stored, not validated, not part of the text hash and not part of the UMA claim: no rule reads it.
/// locale = language of the market text; locales = display locales; topicIndex / regionIndex index the
/// frontend's topic and region lists; iconCID = thumbnail content identifier.
struct MarketMeta {
    bytes2 locale;
    uint8 topicIndex;
    uint8 regionIndex;
    bytes2[] locales;
    string[] customTags;
    string iconCID;
}

// ----- Market record -----
/// @notice A new market's record, built by MarketFactory and registered in Markets.
struct Record {
    address creator; // = msg.sender of the Factory entry point
    uint8 assetIdx; // 0 = STABLE, 1 = ETHLIKE
    uint40 startTime;
    uint40 endTime;
    uint8 n;
    bytes32 textHash;
    uint32 textLength;
    address[] chunks;
}

// ----- Settlement and claims -----
/// @notice One payment Settlement asks Markets to make in a claim.
/// @dev role takes enum Role; the pool and token follow from the role; Markets accepts only 1-9
struct Debit {
    uint256 mid;
    uint8 role;
    uint256 amount;
}

/// @notice One item of a claim.
/// @dev kind takes enum ItemKind. POSITION: b = promoter index pid of the position key, a = 0. With the position key
/// (user, option, promoter) one user can hold several position items in one market; b selects the key.
/// REFERRAL: a = option, b = 0; BOND, CREATOR_FEE: a = b = 0. Settlement._wellFormed enforces this
struct ClaimItem {
    uint8 kind;
    uint256 mid;
    uint256 a;
    uint256 b;
}

/// @notice What one claim item paid.
/// @dev status takes enum ItemStatus
struct ItemResult {
    uint8 status;
    uint256 stableAmt;
    uint256 ethAmt;
    uint256 unrigAmt;
}

/// @notice Totals paid by one claim.
/// @dev stableTotal includes debits from any market's bond pool; (usdcOut, stableDust) is the return of payUsdc, or (0,
/// 0); asEth = out.convertEth && ethTotal > 0; unrigTotal = TRADER_UNRIG + CREATOR_UNRIG + PROMOTER_UNRIG; earlyTotal =
/// Early Rewards credited to the user in this claim (locked in EarlyRewards, not minted now): for each $UNRIG debit,
/// floor(amount * earlyIn / unrigIn) of its market. Markets builds it in payClaims and previewClaim computes it the
/// same way; both match field by field
struct Receipt {
    uint256 stableTotal;
    uint256 usdcOut;
    uint256 stableDust;
    uint256 ethTotal;
    bool asEth;
    uint256 unrigTotal;
    uint256 earlyTotal;
}

/// @notice One reason previewClaim reports that claim would revert.
/// @dev reason takes enum BlockReason; rail takes enum Rail (set for USDC_RAIL, otherwise 0); itemIndex is 0 for
/// whole-batch reasons
struct PreviewBlock {
    uint8 reason;
    uint256 itemIndex;
    uint8 rail;
}

/// @notice The transfers and mints Settlement orders Markets to make when a market settles.
/// @dev Instruction for Markets.applySettlement. There is no release field: every branch releases the market's whole
/// reservation; Markets uses its own reserved as r for releaseAndMint and only checks mintVault + mintTreasury +
/// mintTeam <= reserved. There is no team field: the protocol fee is split only among creator, staking pool and
/// Protocol Treasury
struct SettleOrder {
    uint256 stake;
    uint256 treasury;
    uint256 zeroWinnerRest;
    uint256 mintVault;
    uint256 mintTreasury;
    uint256 mintTeam;
    uint256 bondToTreasury;
    uint256 creatorBondToTreasury;
}

/// @notice What Settlement reads from Markets to settle a market.
/// @dev Returned by Markets.settleInputs(mid, w); w = n means Void, and then the three winning-option fields are 0.
/// Principal, penalty, weight and wBucket fields do not change from endTime on; reserved does not change from endTime
/// until applySettlement, which sets it to 0. The bond counts do not change once the resolution leaves RESOLVING.
/// finalizedReady can go from false to true at any time from endTime on (finalizeOption does not check the resolution).
/// Asset and creator are not included: Settlement._compute does not use them
struct SettleInputs {
    uint8 n;
    uint40 endTime;
    // totalPrincipal: M = sum of every option's current remaining principal; penaltyPool: penalty pool (WP Ch.2)
    uint256 totalPrincipal;
    uint256 penaltyPool;
    uint256 reserved; // this market's mkt.reserved
    // bondEntries: number of bond shares (including the creator's); bondSharesW: bondShares[w]
    uint256 bondEntries;
    uint256 bondSharesW;
    uint256 wPrincipal; // current principal W_w of the winning option (0 when w = n)
    uint256 wWeight; // total winner weight Gw = W_w*T_w(end) - D_w (one read, O(1))
    // reservation bucket of the winning option (mint = reserved - wBucket, WP Ch.6, "Total Supply and Issuance")
    uint256 wBucket;
    /// The only finalization signal: finalizedCount == usedCount; Settlement does not derive it itself.
    /// Stored in the same slot as bondEntries, so it costs no extra cold read
    bool finalizedReady;
}

// SettleInputs does not carry promoDen / promoNum / hasPromo: settlement does no division by weight (the promoter
// reduction is computed at claim time), so only the claim path needs them and they live in ClaimInputs.
// Carrying them here would add four cold slot reads (Mkt slots 5 to 8) to every settle.

/// @notice What Settlement reads from Markets to compute one claim.
/// @dev Per-item state returned by Markets.claimInputs(mid, user, kind, key, pid); kind takes enum InputKind.
/// Only the slots that kind needs are read; other fields are 0. A nonexistent market or key reads 0; no revert.
/// The three weights (posWeight, promoWeight and SettleInputs.wWeight) are all computed by Markets: the weight formula
/// has one implementation, and Settlement never reads T, D or W_SCALE. The position key is (user, option, promoter).
struct ClaimInputs {
    // Mkt slot 0, given for every kind: creator, assetIdx, n, endTime
    address creator;
    uint8 assetIdx;
    uint8 n;
    uint40 endTime;
    /// POSITION_WIN: current principal P of position key pos[mid][user][key][pid] and its allocation weight
    /// P*T_key(end) - D (WP Ch.1, "1.1 Risk Duration Integral (T_acc)")
    uint256 posPrincipal;
    uint256 posWeight;
    /// REFUND: um[mid][user].netOwed = principal still in the market + penalties already paid (the penalty refund of
    /// WP Ch.8, "Economic Consequences of Void" is folded into this one number). The refund is netOwed alone; adding
    /// paid penalties again would refund them twice
    uint256 netOwed;
    /// BOND (key = the correct option w')
    uint256 bondEntries;
    uint256 bondSharesKey;
    uint256 userBondShares;
    uint256 userBondTotal;
    bool creatorBondBound;
    uint8 creatorBondOption;
    /// CREATOR: whether the market ever had a buy-in carrying a referral ID; if false the creator gets the full 40% /
    /// 10% and need not wait for finalization
    bool hasPromo;
    /// CREATOR, REFERRAL: = (finalizedCount == usedCount). While false, promoDen / promoNum are incomplete and
    /// Settlement reverts ItemNotClaimable(index, mid, kind) instead of paying from them
    bool finalizedReady;
    /// CREATOR, REFERRAL: denominator and numerator of the promoter share, computed by Markets. promoDen = sum of every
    /// option's finalized weight + weight frozen at exit = Dtotal + Efroz (the total allocation weight of the market,
    /// WP Ch.7; it includes losing positions and early exits counted at their exit time, WP Ch.7); promoNum = Pprom +
    /// EfrozP (numerator of the creator's reduction, WP Ch.7). The numerator Wr*T_key(end) - Sr + Er includes Er, so
    /// the denominator must include the frozen weight too; otherwise the promoter shares sum to more than 1 and the
    /// last claimer cannot be paid
    uint256 promoDen;
    uint256 promoNum;
    /// REFERRAL: weight of promo key promo[mid][key][pid] = Wr*T_key(end) - Sr + Er (WP Ch.7; computed by Markets)
    uint256 promoWeight;
    /// POSITION_WIN, CREATOR, REFERRAL: the market's Early Rewards allocation mkt.earlyIn (0 until applySettlement;
    /// written once there). Used only by previewClaim to compute Receipt.earlyTotal the same way payClaims does
    uint256 earlyIn;
}

/// @notice A market's settlement record.
/// @dev Settlement record returned by Settlement.record: the raw values of the four storage slots 0 to 3 of
/// Settlement.Rec (computed on the fly while unsettled); Lens converts it into the frozen SettlementRecordInfo. Field
/// order = storage order of the four slots in Settlement.Rec; keep the two in step.
///   slot 0 = mode 8 | w 8 | source 8 | lockAt 40 | Hu 96 | uB 96 (exactly 256 bits)
///   slot 1 = Gw 160 | uC 96;  slot 2 = D 128 | Hf 128;  slot 3 = cF 128 (128 bits spare)
/// cF and uC hold gross amounts: the promoter reduction (Rf, Ru) depends on promoDen, which is complete only once
/// finalizedReady holds, so the net cannot be computed at settlement time.
/// The claim path, Lens and frontends compute the net from promoDen and promoNum.
struct SettleRecord {
    uint8 mode;
    uint8 w;
    uint8 source;
    uint40 lockAt;
    // = floor(mint * 2.5%), gross promoter $UNRIG share (WP Ch.7); 0 in the Gw == 0 sub-branch, where nothing is minted
    uint256 Hu;
    uint256 uB; // = floor(mint * 70%), the traders' share (0 in the Gw == 0 sub-branch: nothing is minted)
    // total winner weight = W_w*T_w(end) - D_w (WP Ch.1, "1.1 Risk Duration Integral (T_acc)"; WP Ch.2; one read, O(1))
    uint256 Gw;
    uint256 uC; // = floor(mint * 10%), gross creator $UNRIG share (the promoter reduction is applied at claim time)
    uint256 D; // distributable profit (0 in the Gw == 0 sub-branch: sent to the treasury)
    uint256 Hf; // = floor(fee * 10%), gross promoter share of the protocol fee
    uint256 cF; // = floor(fee * 40%), gross creator share of the protocol fee
}

// ----- Pricing math inputs and outputs -----
// Pricing runs inside Markets: the accumulators (_syncGlobal / _syncOption, MarketAcc) are internal, and the buy-in
// path makes no external call for the pricing math.
// Only the exit step's input and output are cross-contract types: Markets.exitInputs returns ExitIn, and in the split
// layout MarketsSplit calls MarketMath.exitStep. Both layouts run the same ExitMath.exitStep. Market, option, position
// and promo structs are Markets' own storage, not cross-contract types.
//
// T_acc grows per second by (1 - p) / W = 1/W - 1/M; allocation weight = principal * risk duration integral
// (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
// W_SCALE = 1e36 is the fixed-point scale of the pricing math.
uint256 constant W_SCALE = 1e36; // pricing fixed-point scale

/// @notice Inputs of one exit step of the pricing math.
/// @dev Input of one exit step. Domain: 1 <= h <= pp <= W <= M < CAP, res < 2^96; ExitMath.exitStep must not revert for
/// any input in it
struct ExitIn {
    uint256 W; // current principal of this option
    uint256 M; // current principal of the whole market
    uint256 h; // principal exited in this step
    uint256 pp; // current principal of the position key
    uint256 res; // current $UNRIG reservation of the position key
}

/// @notice Outputs of one exit step of the pricing math.
/// @dev Output of one exit step
struct ExitOut {
    // penalty = min(h, ceil(B * ln(M / (M - h)))), B = M - W (WP Ch.1, "1.2 Early Exit and Penalty Pricing").
    // The cap is min(h, .), not require(pen <= h): for h <= W the exact value is below h and the cap takes up
    // the upward rounding, so a 1-wei exit can return penalty 1 and net 0 instead of reverting
    uint256 penalty;
    uint256 net; // = h - penalty (penalty <= h because of the cap)
    // reservation migration, computed only here (WP Ch.6, "Total Supply and Issuance"): keep, penR, released
    uint256 keep;
    uint256 penR;
    uint256 released;
}

// The exit bookkeeping (Dn, dD, froz) is computed in Markets._exitWrite:
// Dn = fullMulDiv(pos.D, pos.P - h, pos.P) (requires a 512-bit intermediate), dD = pos.D - Dn,
// froz = max(h*T_i - dD, 0). The frozen weight froz only enters the promoter side (market-level Efroz / EfrozP),
// never the profit side.

// ----- Community Sovereign Voting (SovereignVoting) -----
/// @notice One commit of SovereignVoting.commitMany.
struct CommitItem {
    uint256 mid;
    bytes32 hash;
    uint96 amount;
    uint32 maxClassify;
}

/// @notice One reveal of SovereignVoting.revealFor.
struct RevealItem {
    address voter;
    uint8 option;
    bytes32 salt;
}

// ----- Manifest -----
// manifest entry
/// @notice One manifest entry: a manifest name and its address.
struct Entry {
    bytes32 name;
    address a;
}

// ----- Staking raw records (each getter returns one record's stored fields as-is, without computation) -----
/// @notice Raw personal record of a staker.
/// @dev Staking.personalRaw(u): stored fields of acct1 and acct2
struct PersonalRaw {
    uint96 stake;
    uint40 lastAt;
    uint32 keyTail;
    uint32 unreadyHead;
    uint32 nCkpt;
}

/// @notice Raw record of one key of a staker.
/// @dev Staking.keyAt(u, j): g = keyList[u][j]; the other fields are the stored fields of uk1 and uk2 for that key; j
/// >= keyTail returns all zero
struct KeyRaw {
    uint32 g;
    uint96 c;
    uint96 W;
    uint32 nBallots;
    uint32 nDone;
    uint96 X;
    uint40 minPendingR;
    bool ready;
}

/// @notice Raw record of one ballot of a staker.
/// @dev Staking.ballotRaw(u, mid): state takes enum BallotState
struct BallotRaw {
    uint96 amount;
    uint40 R;
    uint8 state;
}

/// @notice Raw global record of the stake ledger.
/// @dev globalRaw(): stored fields of the cut slot; in StakeLedger when split
struct GlobalRaw {
    uint40 cutAt;
    uint128 D;
    uint32 pDone;
    uint32 lastFlag;
}

/// @notice Raw record of one dividend asset of the stake ledger.
/// @dev assetRaw(i): stored fields of asset i in aCut, carry, relCut, flow, heads and cursor; i >= 2 returns all zero;
/// in StakeLedger when split.
/// The last four fields are asset i's four cursors in cursor (uint32[8]): injection and recycle, each with iAct and
/// iFull
struct AssetRaw {
    uint256 aCut;
    uint256 carry;
    uint128 relCut;
    uint128 injected;
    uint128 paidOut;
    uint32 nInj;
    uint32 nRec;
    uint32 injIAct;
    uint32 injIFull;
    uint32 recIAct;
    uint32 recIFull;
}

/// @notice Raw release entry of the stake ledger.
/// @dev entryRaw(i, isRec, n): reads inj[i][n] when isRec is false and rec[i][n] when true (numbered from 1; 0 and
/// out-of-range read all zero); in StakeLedger when split
struct EntryRaw {
    uint24 key;
    uint104 s0;
    uint128 s1;
}

/// @notice One boosted key of a staker (Staking.previewBoost).
/// @dev previewBoost: each ready voted-correct key whose boost window contains nowTs
struct BoostKey {
    uint32 g;
    uint256 W;
    uint256 boost;
    uint256 clipped;
    uint40 startAt;
    uint40 endAt;
}

/// @notice One boost clip change passed from the personal ledger to the global ledger.
/// @dev Cross-contract parameter of StakeLedger.writeCut in the split layout;
/// the unsplit implementation uses the same struct (cross-contract structs are defined only in this file and
/// LensTypes.sol)
struct ClipOp {
    uint32 g;
    int128 delta;
}
