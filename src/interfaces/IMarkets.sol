// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PayIn, PayOut, Record, Debit, Receipt, SettleOrder, SettleInputs, ClaimInputs} from "./UnrigTypes.sol";
import {
    MarketInfo,
    OptionInfo,
    PositionInfo,
    PromoterOptionInfo,
    WeightInfo,
    BondHead,
    BondOptionInfo
} from "./LensTypes.sol";

/// @title IMarkets
/// @notice Per-version markets: holds every market's funds, prices buy-ins and exits, and pays settlements and claims.
/// @dev There is no MATH() constructor parameter or getter: Markets keeps the pricing math in internal pure functions
/// (MarketsSplit deploys its own MarketMath in its constructor). User write entry signatures are fixed across
/// versions; the execution contract's own views are in-version interfaces, and frontends read through Lens. User
/// write entries and quotes use narrow parameter types (option uint8, promoter id uint32, timestamp uint40); the
/// type itself is the upper bound. Positions are always addressed externally by `uint32 pid`, never by `address
/// promoter`. A position is stored under (user, option, pid), with pid fixed at buy-in time by ADMIN.promoterId.
/// Addressing by address would break when a promoter registers after the buy-in (the same address then maps to a
/// new pid and exit reports NoPosition), and an unregistered address would resolve to the pid = 0 (no promoter) key
/// and exit the wrong position. Frontends take pid from the position list.
interface IMarkets {
    // ----- User write entry points (signatures fixed across versions) -----

    /// @notice Buys into option `i` of market `mid` with `amount` of the market's asset, and reserves the $UNRIG
    /// minting quota this buy-in earns (WP Ch.6, "Total Supply and Issuance").
    /// @dev An unregistered promoter is treated as no promoter and the buy-in proceeds. The buy-in entry still takes an
    /// address because referral links carry the address; Markets resolves the pid at execution and writes it into the
    /// position key. A promoter that is the buyer also counts as no promoter (by design, see known issues).
    /// There is no snapshot bound: within one block T does not move (Delta t = 0), so the entry snapshot cannot be
    /// moved by other transactions. Stable markets take PayIn.STABLE or PayIn.USDC and no ETH; ETH-like markets take
    /// PayIn.ETH with msg.value == amount.
    /// Reverts: MarketNotFound(mid) if the market does not exist; MarketNotActive(mid, startTime, endTime) if
    /// block.timestamp is outside [startTime, endTime); InvalidOption if i >= n; ZeroAmount if amount is 0;
    /// PrincipalCapacity if the market's total principal would reach its capacity; PayInNotAllowed if payIn does not
    /// fit the market's asset; UnexpectedEth if ETH is sent where none is taken; EthAmountMismatch if msg.value !=
    /// amount where ETH is taken; DepositShort if Markets receives less than amount; OracleGasShort (ETH-like markets)
    /// if too little gas is left for the price read; and the Converter's rail errors.
    /// @param mid The market id.
    /// @param i The option index (< n).
    /// @param amount The amount, in the market's asset.
    /// @param promoter The promoter address from the referral link, or address(0).
    /// @param payIn How the caller pays (enum PayIn).
    function buyIn(uint256 mid, uint8 i, uint256 amount, address promoter, PayIn payIn) external payable;

    /// @notice Exits `h` of the caller's position (option `i`, promoter id `pid`) before the market ends, paying the
    /// exit penalty into the market's penalty pool and the net amount to the caller.
    /// @dev The position key is (user, option, pid); the caller chooses which key to exit.
    /// minNet = minimum acceptable net proceeds, 0 = no check; it guards against a same-block sandwich (pushing the
    /// other side up first and withdrawing afterwards).
    /// Reverts: MarketNotFound(mid) if the market does not exist; MarketEnded(mid, endTime) if block.timestamp >=
    /// endTime; InvalidOption if i >= n; NoPosition(mid, i, pid) if the key holds no principal; ZeroAmount if h is 0;
    /// ExceedsPosition if h exceeds the key's principal; NetBelowMin(net, minNet) if minNet is not 0 and net < minNet;
    /// and the payout errors of the chosen rails.
    /// @param mid The market id.
    /// @param i The option index.
    /// @param pid The promoter id of the position key (0 = no promoter).
    /// @param h The principal to exit.
    /// @param minNet The minimum net amount accepted; 0 = no check.
    /// @param out The pay-out rails (see PayOut).
    function exit(uint256 mid, uint8 i, uint32 pid, uint256 h, uint256 minNet, PayOut calldata out) external;

    /// @notice Finalizes option `i` of market `mid`: locks its final T_acc.
    /// @dev Finalization (WP Ch.1, "1.1 Risk Duration Integral (T_acc)": when the market ends, the final T_acc value of
    /// each option is locked). Permissionless, anyone may run it, once per option; callable only after endTime; an
    /// option that never had a buy-in contributes 0 and reverts OptionNeverUsed, it needs no finalization.
    /// Once every option that had a buy-in is finalized, finalizedReady is true. Referral items, and creator fee items
    /// of markets with promoters, pay out only when finalizedReady is true and the market settles in OPTION or
    /// ZERO_WINNER mode. Before endTime it reverts MarketNotEnded(mid). Other reverts: MarketNotFound(mid),
    /// InvalidOption, AlreadyFinalized(mid, i).
    /// @param mid The market id.
    /// @param i The option index.
    function finalizeOption(uint256 mid, uint8 i) external;

    // ----- Restricted to fixed callers -----

    /// @notice Registers a market and collects the creation fee plus the creator's bond from the creator.
    /// @dev FACTORY only (OnlyFactory). Emits MarketRegistered, and Paid for the fee sent to the treasury.
    /// @param r The market record built by MarketFactory (see Record).
    /// @param payIn How the creator pays (enum PayIn).
    /// @return mid The new market id.
    function registerMarket(Record calldata r, PayIn payIn) external returns (uint256 mid);

    /// @notice Collects a bond for `option` from `owner` into the market's bond pool.
    /// @dev OUTCOME only (OnlyOutcome). Reverts also MarketNotFound(mid), InvalidOption (option > n), ZeroAddress.
    /// @param mid The market id.
    /// @param owner The bond owner (the reporter or challenger).
    /// @param option The option the bond backs (n = Void).
    /// @param payIn How the owner pays (enum PayIn).
    function depositBond(uint256 mid, address owner, uint8 option, PayIn payIn) external;

    /// @notice Binds the creator's bond, paid at creation, to the creator's reported option.
    /// @dev OUTCOME only (OnlyOutcome). Reverts also CreatorBondAlreadyBound(mid), CreatorCannotReportVoid.
    /// @param mid The market id.
    /// @param option The reported option.
    function bindCreatorBond(uint256 mid, uint8 option) external;

    /// @notice Executes a market's settlement order: mints the market's $UNRIG, books its Early Rewards, and pays the
    /// treasury and staking shares.
    /// @dev SETTLEMENT only (OnlySettlement); once per market (AlreadyApplied). Reverts MarketPoolShort or
    /// ReserveMismatch if the order exceeds the pools or the reservation.
    /// @param mid The market id.
    /// @param o The settlement order (see SettleOrder).
    function applySettlement(uint256 mid, SettleOrder calldata o) external;

    /// @notice Pays a batch of claim debits to `user`.
    /// @dev CLAIMS only (OnlyClaims). Accepts only the claim roles listed under Debit (InvalidRole); each debit is
    /// checked against its market's pool (MarketPoolShort). $UNRIG debits also credit the user's share of the market's
    /// Early Rewards.
    /// @param user The claimant.
    /// @param debits The debits (see Debit).
    /// @param out The pay-out rails (see PayOut).
    /// @return The totals paid (see Receipt).
    function payClaims(address user, Debit[] calldata debits, PayOut calldata out) external returns (Receipt memory);

    // ----- Views for this version's contracts (never revert) -----

    /// @notice The basic facts of market `mid`.
    /// @dev All four fields are in one storage slot; a nonexistent market returns creator = 0.
    /// @param mid The market id.
    /// @return creator The creator.
    /// @return endTime When the market expires.
    /// @return n The number of creator options.
    /// @return startTime When trading opens.
    function brief(uint256 mid) external view returns (address creator, uint40 endTime, uint8 n, uint40 startTime);

    /// @notice Where the market text is stored.
    /// @param mid The market id.
    /// @return textHash keccak256 of abi.encode(title, description, optionLabels).
    /// @return length Byte length of that encoding.
    /// @return chunks The chunk contracts holding it, in order.
    function textRef(uint256 mid) external view returns (bytes32 textHash, uint32 length, address[] memory chunks);

    /// @notice The market text: abi.encode(title, description, optionLabels), read back from the chunks.
    /// @param mid The market id.
    /// @return The encoded text.
    function marketText(uint256 mid) external view returns (bytes memory);

    /// @notice The inputs Settlement needs to settle market `mid` with result `w`.
    /// @dev w = result option (w = n is Void); fields: see SettleInputs in UnrigTypes.sol.
    /// @param mid The market id.
    /// @param w The result option.
    /// @return The settlement inputs.
    function settleInputs(uint256 mid, uint8 w) external view returns (SettleInputs memory);

    /// @notice The inputs Settlement needs to compute one claim of `user`.
    /// @dev kind is enum InputKind (0 POSITION_WIN 1 REFUND 2 BOND 3 CREATOR 4 REFERRAL); key = winning option, correct
    /// side or referral option; pid = promoter id (0 for the other kinds); kind >= 5 or an out-of-range key reads 0,
    /// never reverts.
    /// @param mid The market id.
    /// @param user The claimant.
    /// @param kind The input kind (enum InputKind).
    /// @param key See above.
    /// @param pid See above.
    /// @return The claim inputs (see ClaimInputs).
    function claimInputs(uint256 mid, address user, uint8 kind, uint8 key, uint32 pid)
        external
        view
        returns (ClaimInputs memory);

    /// @notice What buyIn(mid, i, amount, ...) would do now.
    /// @dev Same internal computation as execution; code is enum QuoteCode, checked in order 1 -> 2 -> 3 -> 4 -> 5;
    /// when one of 1-5 hits, the other returns are 0. snap = the entry snapshot T_acc this buy-in would receive.
    /// To display the accrual rate, compute it from T, W of optionView and M of marketView:
    /// increment per second = (1 - W / M) / W (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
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

    /// @notice What exit(mid, i, pid, h, ...) by `user` would do now.
    /// @dev code order 1 -> 8 -> 3 -> 6 -> 4 -> 7 (3 INVALID_OPTION included); released is the output of the exit
    /// step. The position is identified by (option, pid).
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

    // ----- In-version views (called by Lens; return Lens's fixed types directly) -----

    /// @notice Number of markets created in this version; ids run from 1 to this value.
    /// @return The count.
    function marketCount() external view returns (uint256);

    /// @notice Market `mid` as a whole.
    /// @param mid The market id.
    /// @return The market view (see MarketInfo).
    function marketView(uint256 mid) external view returns (MarketInfo memory);

    /// @notice Option `i` of market `mid`.
    /// @dev The returned T, tI, GI are synced to min(now, endTime) (the same internal sync as execution),
    /// so profitWeightTotal and promoWeightTotal are current values; after finalization T is the final value Tend (no
    /// separate copy is stored). The in-view sync is pure computation: it writes no state and moves no amounts. The
    /// stored, unsynced T would understate W*T - D and Wp*T - Dp on a market without trades. W*T - D is this option's
    /// term of the WP Ch.7 denominator and, on the winning option, the WP Ch.2 denominator; Wp*T - Dp is this
    /// option's term of promoNum.
    /// @param mid The market id.
    /// @param i The option index.
    /// @return The option view (see OptionInfo).
    function optionView(uint256 mid, uint8 i) external view returns (OptionInfo memory);

    /// @notice The position key (user, option i, pid) of market `mid`.
    /// @dev Reads the position key (user, option, pid); a nonexistent key returns zero amounts, never reverts.
    /// The returned PositionInfo.claimed is always false here: claim bits live in Settlement, and Markets' reserved
    /// rsv0 bit is always 0 with no other use; Lens fills this bit through a staticcall to
    /// Settlement.positionClaimedOf (see the note under PositionKey in LensTypes.sol).
    /// @param mid The market id.
    /// @param user The position owner.
    /// @param i The option index.
    /// @param pid The promoter id of the position key.
    /// @return The position view (see PositionInfo).
    function positionView(uint256 mid, address user, uint8 i, uint32 pid) external view returns (PositionInfo memory);

    /// @notice What `user` is owed back from market `mid` if it is refunded.
    /// @dev The refund always equals netOwed, which equals remaining principal + penalties paid;
    /// there is no paidPenalty accumulator; to show penalties paid, a frontend computes netOwed - the sum of current
    /// principals. There is no per-user key counter (keys are sparse and there is no key table), so only netOwed is
    /// returned.
    /// @param mid The market id.
    /// @param user The account.
    /// @return netOwed The refund amount.
    function userMarketView(uint256 mid, address user) external view returns (uint256 netOwed);
    // There is no per-user per-option summary and no enumerable per-user key table. Key lists come from events
    // (BoughtIn / Exit) and amounts always from state: after collecting the key set, a frontend reads
    // positionView by key, or several keys at once through Lens positionsByKeys(mid, user, (option, pid)[]);
    // the total on one option is the sum of that option's keys.

    /// @notice Both weight sets of market `mid` in one view (forwarded by Lens weights).
    /// @param mid The market id.
    /// @return The weights (see WeightInfo).
    function weightView(uint256 mid) external view returns (WeightInfo memory);

    /// @notice The bond-pool summary of market `mid` for `user`.
    /// @param mid The market id.
    /// @param user The account.
    /// @return The summary (see BondHead).
    function bondHead(uint256 mid, address user) external view returns (BondHead memory);

    /// @notice The bonds on option `o` of market `mid`, and `user`'s share of them.
    /// @dev o <= n (n is Void); Lens bondPage paginates per option.
    /// @param mid The market id.
    /// @param user The account.
    /// @param o The option index.
    /// @return The option's bonds (see BondOptionInfo).
    function bondOption(uint256 mid, address user, uint8 o) external view returns (BondOptionInfo memory);

    /// @notice The referral account of `promoter` on option `i` of market `mid`.
    /// @dev Reads promo[mid][i][pid] with pid = ADMIN.promoterId(promoter); an unregistered promoter gets 0. Lookup by
    /// address is correct here: a promoter reads its own account, and an unregistered address has none, so the
    /// wrong-position ambiguity of address-based position lookup does not arise. Fields (Wr, Sr, Er) plus the computed
    /// weight. The returned PromoterOptionInfo.claimed is always false here (Markets' reserved rsv0 bit is always 0
    /// with no other use); Lens fills this bit through a staticcall to Settlement.referralClaimedOf(mid, pid).
    /// @param mid The market id.
    /// @param promoter The promoter address.
    /// @param i The option index.
    /// @return The referral account (see PromoterOptionInfo).
    function promoterOption(uint256 mid, address promoter, uint8 i) external view returns (PromoterOptionInfo memory);
    // Markets and MarketsSplit also implement `exitInputs(mid, user, i, pid, h)`, which returns
    // `(uint8 code, ExitIn x)`; it is not part of this interface and is used by the split LensMarkets.
    // Same assembly as inside exit; code as in quoteExit; x is all zeros when the market or input is invalid.
    // There is no buy-in counterpart: a buy-in has no pricing inputs to assemble.

    // ----- Constructor-parameter getters (deployment checks and manifest verification read only these) -----

    /// @notice This version's Admin contract.
    /// @return The Admin address.
    function ADMIN() external view returns (address);

    /// @notice This version's MarketFactory, the only caller of registerMarket.
    /// @return The factory address.
    function FACTORY() external view returns (address);

    /// @notice This version's Settlement, the only caller of applySettlement.
    /// @return The Settlement address.
    function SETTLEMENT() external view returns (address);

    /// @notice This version's claims contract, the only caller of payClaims.
    /// @return The claims address.
    function CLAIMS() external view returns (address);

    /// @notice This version's Outcome, the only caller of depositBond and bindCreatorBond.
    /// @return The Outcome address.
    function OUTCOME() external view returns (address);

    /// @notice The $UNRIG token.
    /// @return The token address.
    function TOKEN() external view returns (address);

    /// @notice The price oracle used to size minting reservations of ETH-like buy-ins.
    /// @return The oracle address.
    function ORACLE() external view returns (address);
    // There is no MATH() getter and no "math" manifest entry

    /// @notice The contract that holds the dividend assets and implements inject.
    /// @return The staking ledger address.
    function STAKING() external view returns (address);

    /// @notice The Converter used for USDC and ETH pay-ins and payouts.
    /// @return The Converter address.
    function CONVERTER() external view returns (address);

    /// @notice The stable asset.
    /// @return The stable-asset address.
    function STABLE() external view returns (address);

    /// @notice The ETH-like asset.
    /// @return The ETH-like asset address.
    function ETHLIKE() external view returns (address);

    /// @notice Whether ETH-like buy-ins are paid in native ETH and wrapped.
    /// @return True when native ETH is wrapped into ETHLIKE.
    function NATIVE_WRAP() external view returns (bool);

    /// @notice The market creation fee, in the stable asset.
    /// @return The fee.
    function CREATE_FEE() external view returns (uint256);

    /// @notice One bond, in the stable asset.
    /// @return The bond amount.
    function BOND() external view returns (uint256);

    // ----- Events -----

    /// @notice A market was registered.
    /// @param mid The market id.
    /// @param creator The creator.
    /// @param asset The market's asset.
    /// @param startTime When trading opens.
    /// @param endTime When the market expires.
    /// @param n The number of creator options.
    /// @param textHash keccak256 of the encoded market text.
    /// @param textLength Byte length of the encoded market text.
    event MarketRegistered(
        uint256 indexed mid,
        address indexed creator,
        address asset,
        uint40 startTime,
        uint40 endTime,
        uint8 n,
        bytes32 textHash,
        uint32 textLength
    );
    // The three events below have fixed signatures (topic0) from this version's first deployment.

    /// @notice A buy-in.
    /// @dev tSnapshot = this buy-in's entry snapshot T_i. The position key is (user, option, pid); indexers need no
    /// per-buy-in id. The event records the promoter address (the zero address if not registered); match it to pid
    /// through PromoterRegistered.
    /// @param mid The market id.
    /// @param user The buyer.
    /// @param option The option index.
    /// @param promoter The promoter, or address(0).
    /// @param amount The amount.
    /// @param tSnapshot The entry snapshot T_i.
    /// @param reserveRequested The $UNRIG minting quota requested.
    /// @param reserveGot The quota reserved.
    event BoughtIn(
        uint256 indexed mid,
        address indexed user,
        uint8 indexed option,
        address promoter,
        uint256 amount,
        uint256 tSnapshot,
        uint256 reserveRequested,
        uint256 reserveGot
    );

    /// @notice An exit.
    /// @dev frozenWeight = weight of the exited part, frozen at exit time and counted only on the referral side;
    /// indexers need it to recompute the market-level frozen weights (efroz / efrozP).
    /// @param mid The market id.
    /// @param user The position owner.
    /// @param option The option index.
    /// @param pid The promoter id of the position key.
    /// @param h The principal exited.
    /// @param penalty The exit penalty.
    /// @param net The net amount paid.
    /// @param frozenWeight The frozen weight of the exited part.
    /// @param released The $UNRIG reservation released.
    event Exit(
        uint256 indexed mid,
        address indexed user,
        uint8 indexed option,
        uint32 pid,
        uint256 h,
        uint256 penalty,
        uint256 net,
        uint256 frozenWeight,
        uint256 released
    );

    /// @notice An option was finalized.
    /// @dev Option finalization (WP Ch.1, "1.1 Risk Duration Integral (T_acc)"); weightAll = W_i*T_i(end) - D_i,
    /// weightPromo = Wp_i*T_i(end) - Dp_i, so indexers and auditors can check per option how promoDen and promoNum
    /// accumulate.
    /// @param mid The market id.
    /// @param option The option index.
    /// @param tEndValue The final T_i.
    /// @param weightAll The option's total weight.
    /// @param weightPromo The option's promoter-tagged weight.
    event OptionFinalized(
        uint256 indexed mid, uint8 indexed option, uint256 tEndValue, uint256 weightAll, uint256 weightPromo
    );

    /// @notice A bond was deposited.
    /// @param mid The market id.
    /// @param owner The bond owner.
    /// @param option The option the bond backs.
    event BondDeposited(uint256 indexed mid, address indexed owner, uint8 option);

    /// @notice The creator's bond was bound to the creator's reported option.
    /// @param mid The market id.
    /// @param option The option.
    event CreatorBondBound(uint256 indexed mid, uint8 option);

    /// @notice Funds left a market.
    /// @dev role is enum Role (0-16; 16 CREATE_FEE = the 50 paid to the treasury at market creation).
    /// Rounding dust stays in the pool and is not minted; there is no dust role and no payDust entry.
    /// @param mid The market id.
    /// @param to The recipient.
    /// @param role Why it was paid (enum Role).
    /// @param token The token paid.
    /// @param amount The amount.
    event Paid(uint256 indexed mid, address indexed to, uint8 role, address token, uint256 amount);
}
