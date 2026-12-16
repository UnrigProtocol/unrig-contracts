// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {
    PayOut,
    Debit,
    ClaimItem,
    ItemResult,
    Receipt,
    PreviewBlock,
    SettleOrder,
    SettleInputs,
    ClaimInputs,
    SettleRecord,
    Status,
    Mode,
    ItemKind,
    ItemStatus,
    BlockReason,
    InputKind,
    Role,
    BOND
} from "./interfaces/UnrigTypes.sol";
import {Entitlement, ReferralItem} from "./interfaces/LensTypes.sol";
import {ISettlement, IClaims} from "./interfaces/ISettlement.sol";
import {IMarkets} from "./interfaces/IMarkets.sol";
import {IOutcome} from "./interfaces/IOutcome.sol";
import {IAdmin} from "./interfaces/IAdmin.sol";
import {IConverter} from "./interfaces/IConverter.sol";
import {IUnrigToken} from "./interfaces/IUnrigToken.sol";
import {IEarlyRewards} from "./interfaces/IEarlyRewards.sol";
import {FixedPointMathLib} from "./lib/FixedPointMathLib.sol";
// FixedPointMathLib is an unmodified copy of Solady FixedPointMathLib v0.1.26
// (commit acd959aa4bd04720d640bf4e6a5c71037510cc4b).
import {
    Reentrant,
    MarketNotFound,
    NotSettleable,
    AlreadySettled,
    InvalidClaimItem,
    ItemNotClaimable,
    NothingToClaim,
    ZeroAddress
} from "./interfaces/UnrigErrors.sol";

/// @title Settlement
/// @notice Settles markets and pays claims.
/// @dev Implements both ISettlement and IClaims.
/// State: a four-slot settlement record per market (slots 0 to 3 of Rec) and three claim-bit tables.
/// Errors are declared only in UnrigErrors.sol; the reentrancy lock is the nonReentrant modifier.
/// @custom:security-contact security@unrig.io
contract Settlement is ISettlement, IClaims {
    // ----- Constructor parameters (public getters of the same name) -----
    /// @inheritdoc ISettlement
    address public immutable override(ISettlement, IClaims) MARKETS;
    /// @inheritdoc ISettlement
    address public immutable override OUTCOME;
    /// @inheritdoc ISettlement
    address public immutable override ADMIN;
    /// @inheritdoc IClaims
    address public immutable override CONVERTER;

    /// Reentrancy lock slot: keccak256("unrig.lock.settlement"), written as a hex literal
    bytes32 internal constant LOCK_SLOT = 0x98f84f1c8cd4ab381ae55c09fe05701e411d7996016595540cd08620c019a106;

    // ----- Settlement record rec[mid]: four slots, 0 to 3 (field order = storage order) -----
    struct Rec {
        // slot 0: mode, w, source, lockAt, Hu, uB
        uint8 mode;
        uint8 w;
        uint8 source;
        uint40 lockAt;
        uint96 Hu;
        uint96 uB;
        // slot 1: Gw, uC
        uint160 Gw;
        uint96 uC;
        // slot 2: D, Hf
        uint128 D;
        uint128 Hf;
        // slot 3: cF
        uint128 cF;
    }

    mapping(uint256 => Rec) internal rec;

    // ----- Claim bits -----
    // bit 1 POSITION (pid = 0), 2 BOND, 4 CREATOR_FEE, 8 CREATOR_BOND
    mapping(uint256 => mapping(address => uint8)) internal claimed;
    // position keys with a promoter (pid != 0)
    mapping(uint256 => mapping(address => mapping(uint32 => bool))) internal positionClaimed;
    mapping(uint256 => mapping(uint32 => uint256)) internal refClaimed; // bit i set = (pid, option i) claimed

    // ----- Internal structs (not shared across contracts) -----
    /// Output of _compute: the record, the settlement order, and three values used only in the event
    struct Comp {
        Rec r;
        SettleOrder o;
        uint256 gross;
        uint256 fee;
        uint256 mint;
    }

    /// Output of _entitled
    struct Ent {
        uint8 assetIdx;
        uint256 principal;
        uint256 profit;
        uint256 unrig;
        uint256 refund;
        uint256 bondHolder;
        uint256 creatorBond;
        uint256 cFee;
        uint256 cUnrig;
        uint256 pFee;
        uint256 pUnrig;
        uint256 earlyIn; // the market's mkt.earlyIn (POSITION_WIN, CREATOR, REFERRAL); used only by previewClaim
        bool notReady;
    }

    /// Output of _owed: claim status, two debits and the per-item result
    struct Owed {
        uint8 status;
        bool notReady;
        ItemResult res;
        Debit d1;
        Debit d2;
        uint256 earlyIn; // = Ent.earlyIn; used only by previewClaim
    }

    /// Loop state of claim (a memory struct because of the legacy pipeline's 16-slot stack limit)
    struct Ctx {
        address user;
        uint32 pid;
        bool pidRead;
        bool anyPaid;
        bool runSet;
        uint256 nd;
        uint256 na;
        uint256 runMid;
        uint256[16] runPos;
        ItemResult[] results;
        Debit[] debits;
        uint256[] applyMids;
        SettleOrder[] applyOrders;
    }

    /// Loop state of previewClaim
    struct PCtx {
        address user;
        uint32 pid;
        bool pidRead;
        bool anyPaid;
        bool lastSet;
        uint256 lastMid;
        uint256 nb;
        uint256 stableTotal;
        uint256 ethTotal;
        uint256 unrigTotal;
        Rec last;
        ItemResult[] results;
        PreviewBlock[] blocks;
        bytes32[] seen;
        // Early Rewards, computed exactly as Markets.payClaims does: claim merges the non-zero debits of one role
        // within a run of consecutive items of one market (_push), and payClaims floors each merged $UNRIG debit
        // times earlyIn / unrigIn. The run state below mirrors _push.
        uint256 earlyTotal;
        bool runSet;
        uint256 runMid;
        uint256 runEarlyIn;
        uint256 runUnrigIn;
        uint256[3] runAcc; // TRADER_UNRIG, CREATOR_UNRIG, PROMOTER_UNRIG
        // Markets this batch would settle inline: claim applies them in order of first appearance, and each
        // applySettlement calls EarlyRewards.allocate after its mint; simulated here with quoteAllocate
        bool lastSim;
        uint256 lastEarly;
        bool simInit;
        address early;
        uint256 simMinted;
        uint256 simAllocated;
        uint256 ns;
        uint256[] simMid;
        uint256[] simEarly;
    }

    /// @dev Settlement makes no external calls in the constructor and emits no events.
    /// Reverts: ZeroAddress if any argument is the zero address.
    /// @param markets This version's Markets; immutable.
    /// @param outcome This version's Outcome; immutable.
    /// @param admin This version's Admin; immutable.
    /// @param converter This version's Converter; immutable.
    constructor(address markets, address outcome, address admin, address converter) {
        if (markets == address(0) || outcome == address(0) || admin == address(0) || converter == address(0)) {
            revert ZeroAddress();
        }
        MARKETS = markets;
        OUTCOME = outcome;
        ADMIN = admin;
        CONVERTER = converter;
    }

    /// @dev Transient-storage lock, listed first among modifiers. A `return` in the function body
    /// still runs the code after `_`, so the lock is always cleared.
    modifier nonReentrant() {
        bytes32 s = LOCK_SLOT;
        bool held;
        assembly ("memory-safe") {
            held := tload(s)
        }
        if (held) revert Reentrant();
        assembly ("memory-safe") {
            tstore(s, 1)
        }
        _;
        assembly ("memory-safe") {
            tstore(s, 0)
        }
    }

    // ----- settle -----

    /// @inheritdoc ISettlement
    function settle(uint256 mid) external override nonReentrant {
        if (rec[mid].mode != 0) revert AlreadySettled(mid);
        (uint8 st, uint8 result, uint8 src, uint40 lockAt) = IOutcome(OUTCOME).resolution(mid);
        if (st == uint8(Status.NONE)) revert MarketNotFound(mid);
        if (st == uint8(Status.OPEN) || st == uint8(Status.RESOLVING)) revert NotSettleable(mid);
        Comp memory c = _compute(mid, st, result, src, lockAt);
        rec[mid] = c.r; // all state writes of this entry point end here
        emit Settled(mid, c.r.mode, result, src, lockAt, c.gross, c.fee, c.mint, c.r.Gw, 0);
        IMarkets(MARKETS).applySettlement(mid, c.o); // the only state-changing call, made last
    }

    // ----- Status-to-mode mapping and settlement computation (view; single implementation) -----

    function _mode(uint8 st, uint8 result, uint8 n, uint256 wPrincipal) internal pure returns (uint8) {
        if (st == uint8(Status.GOV_FAILED)) return uint8(Mode.GOV_FAIL);
        if (result == n) return uint8(Mode.VOID);
        return wPrincipal == 0 ? uint8(Mode.ZERO_WINNER) : uint8(Mode.OPTION);
    }

    /// @dev mode of a settled record -> resolution status
    function _statusOf(uint8 mode) internal pure returns (uint8) {
        if (mode == uint8(Mode.GOV_FAIL)) return uint8(Status.GOV_FAILED);
        return uint8(Status.LOCKED);
    }

    function _compute(uint256 mid, uint8 st, uint8 result, uint8 src, uint40 lockAt)
        internal
        view
        returns (Comp memory c)
    {
        uint8 w = st == uint8(Status.LOCKED) ? result : 0;
        // One staticcall. Every field read here is fixed from the end of RESOLVING until applySettlement
        // (finalizedReady is not, and is not read).
        SettleInputs memory In = IMarkets(MARKETS).settleInputs(mid, w);
        uint256 pool = In.bondEntries * BOND;
        c.gross = In.totalPrincipal + In.penaltyPool; // WP Ch.2
        uint8 mode = _mode(st, result, In.n, In.wPrincipal);
        c.r.mode = mode;
        c.r.w = w;
        c.r.source = src;
        c.r.lockAt = lockAt;
        if (mode == uint8(Mode.OPTION)) {
            _computeOption(c, In, pool);
        } else if (mode == uint8(Mode.ZERO_WINNER)) {
            _computeZeroWinner(c, In, pool);
        } else if (mode == uint8(Mode.VOID)) {
            // WP Ch.8, "Economic Consequences of Void": no local support for Void, whole bond pool to the
            // Protocol Treasury
            c.o.bondToTreasury = In.bondSharesW == 0 ? pool : 0;
        } else if (mode == uint8(Mode.GOV_FAIL)) {
            // WP Ch.4, "Timeline Overview"; WP Ch.5, "Governance Failure": only the creator's 100 USDC bond is
            // confiscated
            c.o.creatorBondToTreasury = BOND;
        }
    }

    /// @dev OPTION mode, including the Gw == 0 sub-branch
    function _computeOption(Comp memory c, SettleInputs memory In, uint256 pool) internal pure {
        uint256 profit = c.gross - In.wPrincipal; // WP Ch.2
        uint256 fee = (profit * 15) / 100; // WP Ch.2
        uint256 D = profit - fee; // WP Ch.2
        uint256 mint = In.reserved - In.wBucket; // WP Ch.6, "Total Supply and Issuance"
        c.fee = fee;
        c.mint = mint;
        c.r.Gw = uint160(In.wWeight); // WP Ch.1, "1.1 Risk Duration Integral (T_acc)", WP Ch.2
        c.r.cF = uint128((fee * 40) / 100); // WP Ch.2
        c.r.Hf = uint128((fee * 10) / 100); // WP Ch.2, WP Ch.7
        c.r.D = uint128(D);
        c.r.uB = uint96((mint * 70) / 100); // WP Ch.6, "Distribution"
        c.r.uC = uint96((mint * 10) / 100); // WP Ch.6, "Distribution"
        c.r.Hu = uint96((mint * 25) / 1000); // WP Ch.7
        c.o.stake = (fee * 40) / 100;
        c.o.treasury = (fee * 20) / 100; // no team share of the protocol fee
        c.o.mintVault = uint256(c.r.uB) + c.r.uC;
        c.o.mintTreasury = (mint * 15) / 100;
        c.o.mintTeam = (mint * 5) / 100;
        // WP Ch.4, "Bond Pool Settlement Rules". A market with no result submitted before 108h has no bond
        // shares at all (closing challenges are refused there), so pool is the creator's 100 alone and it goes
        // to the treasury here (WP Ch.4, "Bond Pool Settlement Rules")
        c.o.bondToTreasury = In.bondSharesW == 0 ? pool : 0;
        if (In.wWeight == 0) {
            // Gw == 0: the winning option has principal but zero total allocation weight. Settled like zero
            // winners for the profit and $UNRIG (WP Ch.4, "5. Special Cases"; WP Ch.6 (opening paragraph);
            // WP Ch.6, "Distribution"): D goes to the Protocol Treasury and no $UNRIG is minted, so the
            // reservation is released in full. Winners get their principal back; the fee is split as usual.
            c.o.zeroWinnerRest = D;
            c.r.D = 0;
            c.mint = 0;
            c.r.uB = 0;
            c.r.uC = 0;
            c.r.Hu = 0;
            c.o.mintVault = 0;
            c.o.mintTreasury = 0;
            c.o.mintTeam = 0;
        }
    }

    /// @dev ZERO_WINNER mode (WP Ch.4, "5. Special Cases")
    function _computeZeroWinner(Comp memory c, SettleInputs memory In, uint256 pool) internal pure {
        uint256 fee = (c.gross * 15) / 100; // protocol fee is taken on the total fund pool
        c.fee = fee;
        c.r.cF = uint128((fee * 40) / 100);
        c.r.Hf = uint128((fee * 10) / 100);
        c.o.stake = (fee * 40) / 100;
        c.o.treasury = (fee * 20) / 100;
        c.o.zeroWinnerRest = c.gross - fee;
        c.o.bondToTreasury = In.bondSharesW == 0 ? pool : 0;
        // mint = 0: the reservation is released in full (WP Ch.4, "5. Special Cases")
    }

    // ----- claim: two phases -----

    /// @inheritdoc IClaims
    function claim(ClaimItem[] calldata items, PayOut calldata out)
        external
        override
        nonReentrant
        returns (ItemResult[] memory results, Receipt memory receipt)
    {
        Ctx memory x = _ctx(items.length);
        // Phase 1: only staticcalls to views; writes go to this contract's storage only
        for (uint256 i = 0; i < items.length; ++i) {
            _claimItem(x, items[i], i);
        }
        if (!x.anyPaid) revert NothingToClaim();
        // Phase 2: state-changing calls; all of this contract's state is already written
        for (uint256 j = 0; j < x.na; ++j) {
            IMarkets(MARKETS).applySettlement(x.applyMids[j], x.applyOrders[j]);
        }
        Debit[] memory ds = x.debits;
        uint256 nd = x.nd;
        assembly ("memory-safe") {
            mstore(ds, nd)
        }
        receipt = IMarkets(MARKETS).payClaims(x.user, ds, out); // last step
        results = x.results;
    }

    function _ctx(uint256 k) internal view returns (Ctx memory x) {
        x.user = msg.sender;
        x.results = new ItemResult[](k);
        x.debits = new Debit[](2 * k);
        x.applyMids = new uint256[](k);
        x.applyOrders = new SettleOrder[](k);
    }

    /// @dev Loop body of claim (split out to relieve stack depth)
    function _claimItem(Ctx memory x, ClaimItem memory it, uint256 i) internal {
        if (!_wellFormed(it)) revert InvalidClaimItem(i);
        Rec memory r = _settleInline(x, it, i);
        if (it.kind == uint8(ItemKind.REFERRAL) && !x.pidRead) {
            x.pid = IAdmin(ADMIN).promoterId(x.user); // read at most once per batch
            x.pidRead = true;
        }
        Owed memory o = _owed(it, x.user, x.pid, r);
        // option finalization incomplete: not claimable yet
        if (o.notReady) revert ItemNotClaimable(i, it.mid, it.kind);
        if (o.status == uint8(ItemStatus.PAID)) {
            _mark(it, x.user, x.pid);
            _push(x, o.d1);
            _push(x, o.d2);
            x.anyPaid = true;
        }
        x.results[i] = o.res;
        emit ItemClaimed(it.mid, x.user, it.kind, it.a, it.b, o.status);
    }

    /// @dev Lazily settles an unsettled market (record written to storage, order queued for phase 2);
    /// for a settled market the stored record is read back
    function _settleInline(Ctx memory x, ClaimItem memory it, uint256 i) internal returns (Rec memory r) {
        Rec storage rs = rec[it.mid];
        if (rs.mode != 0) return rs;
        (uint8 st, uint8 result, uint8 src, uint40 lockAt) = IOutcome(OUTCOME).resolution(it.mid);
        if (st == uint8(Status.NONE)) revert MarketNotFound(it.mid);
        if (st == uint8(Status.OPEN) || st == uint8(Status.RESOLVING)) revert ItemNotClaimable(i, it.mid, it.kind);
        Comp memory c = _compute(it.mid, st, result, src, lockAt);
        rec[it.mid] = c.r;
        x.applyMids[x.na] = it.mid;
        x.applyOrders[x.na] = c.o;
        ++x.na;
        emit Settled(it.mid, c.r.mode, result, src, lockAt, c.gross, c.fee, c.mint, c.r.Gw, 0);
        return c.r;
    }

    /// @dev Item well-formedness check
    function _wellFormed(ClaimItem memory it) internal pure returns (bool) {
        if (it.kind > uint8(ItemKind.CREATOR_BOND)) return false;
        if (it.kind != uint8(ItemKind.POSITION) && it.b != 0) return false;
        if (it.b > type(uint32).max) return false;
        if (it.kind != uint8(ItemKind.REFERRAL) && it.a != 0) return false;
        return true;
    }

    /// @dev Sets the claim bit of a PAID item
    function _mark(ClaimItem memory it, address user, uint32 pid) internal {
        if (it.kind == uint8(ItemKind.POSITION)) {
            if (it.b == 0) claimed[it.mid][user] |= 1;
            else positionClaimed[it.mid][user][uint32(it.b)] = true;
        } else if (it.kind == uint8(ItemKind.BOND)) {
            claimed[it.mid][user] |= 2;
        } else if (it.kind == uint8(ItemKind.CREATOR_FEE)) {
            claimed[it.mid][user] |= 4;
        } else if (it.kind == uint8(ItemKind.CREATOR_BOND)) {
            claimed[it.mid][user] |= 8;
        } else {
            refClaimed[it.mid][pid] |= (uint256(1) << it.a);
        }
    }

    /// @dev Merges debits of the same role across consecutive items of the same market; zero-amount debits are dropped
    function _push(Ctx memory x, Debit memory d) internal pure {
        if (d.amount == 0) return;
        if (!x.runSet || d.mid != x.runMid) {
            x.runMid = d.mid;
            x.runSet = true;
            delete x.runPos;
        }
        uint256 p = x.runPos[d.role];
        if (p != 0) {
            x.debits[p - 1].amount += d.amount;
        } else {
            x.debits[x.nd] = d;
            ++x.nd;
            x.runPos[d.role] = x.nd;
        }
    }

    // ----- _owed and _entitled (view; shared by claim, previewClaim and the entitlement views) -----

    function _owed(ClaimItem memory it, address user, uint32 pid, Rec memory r) internal view returns (Owed memory o) {
        // claim bits (checked first)
        bool already;
        if (it.kind == uint8(ItemKind.POSITION)) {
            already = it.b == 0 ? (claimed[it.mid][user] & 1) != 0 : positionClaimed[it.mid][user][uint32(it.b)];
        } else if (it.kind == uint8(ItemKind.BOND)) {
            already = (claimed[it.mid][user] & 2) != 0;
        } else if (it.kind == uint8(ItemKind.CREATOR_FEE)) {
            already = (claimed[it.mid][user] & 4) != 0;
        } else if (it.kind == uint8(ItemKind.CREATOR_BOND)) {
            already = (claimed[it.mid][user] & 8) != 0;
        } else {
            already = it.a <= 254 && ((refClaimed[it.mid][pid] >> it.a) & 1) != 0;
        }
        if (already) {
            o.status = uint8(ItemStatus.ALREADY_CLAIMED);
            o.res.status = o.status;
            return o;
        }
        Ent memory e = _entitled(it, user, pid, r);
        if (e.notReady) {
            o.notReady = true;
            // NOT_READY is set only here. _owed is shared by claim and previewClaim, so both agree;
            // claim reverts on notReady (in _claimItem), so only previewClaim returns this status.
            o.status = uint8(ItemStatus.NOT_READY);
            o.res.status = o.status;
            return o;
        }
        o.d1.mid = it.mid;
        o.d2.mid = it.mid;
        if (it.kind == uint8(ItemKind.POSITION)) {
            if (r.mode == uint8(Mode.OPTION)) {
                o.d1.role = uint8(Role.TRADER);
                o.d1.amount = e.principal + e.profit;
                o.d2.role = uint8(Role.TRADER_UNRIG);
                o.d2.amount = e.unrig;
            } else {
                o.d1.role = uint8(Role.REFUND);
                o.d1.amount = e.refund;
            }
        } else if (it.kind == uint8(ItemKind.BOND)) {
            o.d1.role = uint8(Role.BOND_HOLDER); // d2 stays zero: the creator's share is the CREATOR_BOND item
            o.d1.amount = e.bondHolder;
        } else if (it.kind == uint8(ItemKind.CREATOR_BOND)) {
            o.d1.role = uint8(Role.CREATOR_BOND);
            o.d1.amount = e.creatorBond;
        } else if (it.kind == uint8(ItemKind.CREATOR_FEE)) {
            o.d1.role = uint8(Role.CREATOR);
            o.d1.amount = e.cFee;
            o.d2.role = uint8(Role.CREATOR_UNRIG);
            o.d2.amount = e.cUnrig;
        } else {
            o.d1.role = uint8(Role.PROMOTER);
            o.d1.amount = e.pFee;
            o.d2.role = uint8(Role.PROMOTER_UNRIG);
            o.d2.amount = e.pUnrig;
        }
        if (o.d1.amount == 0 && o.d2.amount == 0) {
            o.status = uint8(ItemStatus.NOTHING_OWED); // NOTHING_OWED if and only if both debits are 0
            o.res.status = o.status;
            return o;
        }
        o.status = uint8(ItemStatus.PAID);
        o.res.status = o.status;
        o.earlyIn = e.earlyIn;
        _addAmt(o.res, o.d1.role, e.assetIdx, o.d1.amount);
        _addAmt(o.res, o.d2.role, e.assetIdx, o.d2.amount);
    }

    /// @dev Asset bucketing: option-pool roles by assetIdx; the two bond roles go to stable; the three
    /// _UNRIG roles go to unrig
    function _addAmt(ItemResult memory res, uint8 role, uint8 assetIdx, uint256 amt) internal pure {
        if (amt == 0) return;
        if (role >= uint8(Role.TRADER_UNRIG)) {
            res.unrigAmt += amt;
        } else if (role == uint8(Role.BOND_HOLDER) || role == uint8(Role.CREATOR_BOND)) {
            res.stableAmt += amt;
        } else if (assetIdx == 0) {
            res.stableAmt += amt;
        } else {
            res.ethAmt += amt;
        }
    }

    function _entitled(ClaimItem memory it, address user, uint32 pid, Rec memory r)
        internal
        view
        returns (Ent memory e)
    {
        IMarkets m = IMarkets(MARKETS);
        if (it.kind == uint8(ItemKind.POSITION)) {
            if (r.mode == uint8(Mode.OPTION)) {
                ClaimInputs memory c = m.claimInputs(it.mid, user, uint8(InputKind.POSITION_WIN), r.w, uint32(it.b));
                e.assetIdx = c.assetIdx;
                e.earlyIn = c.earlyIn;
                e.principal = c.posPrincipal; // WP Ch.2: current principal in the winning option
                if (r.Gw != 0) {
                    e.profit = FixedPointMathLib.fullMulDiv(c.posWeight, r.D, r.Gw); // WP Ch.2
                    e.unrig = FixedPointMathLib.fullMulDiv(c.posWeight, r.uB, r.Gw); // WP Ch.6, "Distribution"
                }
            } else if (r.mode != uint8(Mode.ZERO_WINNER)) {
                if (it.b != 0) return e; // one refund item per user (b = 0)
                ClaimInputs memory c = m.claimInputs(it.mid, user, uint8(InputKind.REFUND), 0, 0);
                e.assetIdx = c.assetIdx;
                // = current principal of all positions + penalties paid (WP Ch.8, "Economic Consequences of Void")
                e.refund = c.netOwed;
            }
            // ZERO_WINNER: all zero (WP Ch.4, "5. Special Cases")
        } else if (it.kind == uint8(ItemKind.BOND) || it.kind == uint8(ItemKind.CREATOR_BOND)) {
            _entitledBond(e, it.mid, user, r); // both shares; _owed pays the one the item names
        } else if (it.kind == uint8(ItemKind.CREATOR_FEE)) {
            if (r.mode != uint8(Mode.OPTION) && r.mode != uint8(Mode.ZERO_WINNER)) return e;
            ClaimInputs memory c = m.claimInputs(it.mid, user, uint8(InputKind.CREATOR), 0, 0);
            e.assetIdx = c.assetIdx;
            e.earlyIn = c.earlyIn;
            if (user != c.creator) return e;
            if (!c.hasPromo) {
                e.cFee = r.cF; // no promoter: full 40% / 10% (WP Ch.3, WP Ch.7)
                e.cUnrig = r.uC;
                return e;
            }
            if (!c.finalizedReady) {
                e.notReady = true; // denominator not final yet
                return e;
            }
            uint256 rf;
            uint256 ru;
            if (c.promoDen != 0) {
                rf = FixedPointMathLib.fullMulDivUp(r.Hf, c.promoNum, c.promoDen);
                if (rf > r.Hf) rf = r.Hf;
                ru = FixedPointMathLib.fullMulDivUp(r.Hu, c.promoNum, c.promoDen);
                if (ru > r.Hu) ru = r.Hu;
            }
            e.cFee = r.cF - rf; // WP Ch.7: 40% -> 30%, reduced linearly by the promoter weight ratio
            e.cUnrig = r.uC - ru;
        } else {
            if (r.mode != uint8(Mode.OPTION) && r.mode != uint8(Mode.ZERO_WINNER)) return e;
            if (pid == 0 || it.a > 254) return e;
            ClaimInputs memory c = m.claimInputs(it.mid, user, uint8(InputKind.REFERRAL), uint8(it.a), pid);
            e.assetIdx = c.assetIdx;
            e.earlyIn = c.earlyIn;
            if (it.a >= c.n) return e;
            if (!c.finalizedReady) {
                e.notReady = true;
                return e;
            }
            if (c.promoDen == 0) return e;
            e.pFee = FixedPointMathLib.fullMulDiv(r.Hf, c.promoWeight, c.promoDen); // WP Ch.7
            e.pUnrig = FixedPointMathLib.fullMulDiv(r.Hu, c.promoWeight, c.promoDen);
        }
    }

    /// @dev BOND and CREATOR_BOND items (split out to relieve stack depth)
    function _entitledBond(Ent memory e, uint256 mid, address user, Rec memory r) internal view {
        bool shareMode = r.mode == uint8(Mode.OPTION) || r.mode == uint8(Mode.ZERO_WINNER) || r.mode == uint8(Mode.VOID);
        ClaimInputs memory c = IMarkets(MARKETS).claimInputs(mid, user, uint8(InputKind.BOND), shareMode ? r.w : 0, 0);
        e.assetIdx = c.assetIdx;
        uint256 pool = c.bondEntries * BOND;
        if (shareMode) {
            uint256 cnt = c.bondSharesKey;
            // whole pool already sent to the Protocol Treasury at settlement
            // (WP Ch.4, "Bond Pool Settlement Rules"; WP Ch.8, "Economic Consequences of Void")
            if (cnt == 0) return;
            uint256 uc = (user == c.creator && c.creatorBondBound && c.creatorBondOption == r.w) ? 1 : 0;
            // WP Ch.4, "Bond Pool Settlement Rules"; floored separately from creatorBond
            e.bondHolder = (c.userBondShares * pool) / cnt;
            e.creatorBond = (uc * pool) / cnt;
        } else if (r.mode == uint8(Mode.GOV_FAIL)) {
            // non-creator bonds refunded at face value (WP Ch.4, "Timeline Overview"; WP Ch.5, "Governance Failure")
            e.bondHolder = c.userBondTotal * BOND;
        }
    }

    // ----- previewClaim (never reverts; shares _compute, _owed and _entitled with claim) -----

    /// @inheritdoc IClaims
    function previewClaim(address user, ClaimItem[] calldata items, PayOut calldata out)
        external
        view
        override
        returns (ItemResult[] memory results, Receipt memory receipt, PreviewBlock[] memory blocks)
    {
        PCtx memory x = _pctx(user, items.length);
        for (uint256 i = 0; i < items.length; ++i) {
            _previewItem(x, items[i], i);
        }
        if (!x.anyPaid) _block(x, uint8(BlockReason.NOTHING_TO_CLAIM), 0, 0);
        _flushRun(x);
        receipt = _previewReceipt(x, out);
        blocks = x.blocks;
        uint256 nb = x.nb;
        assembly ("memory-safe") {
            mstore(blocks, nb)
        }
        results = x.results;
    }

    function _pctx(address user, uint256 k) internal pure returns (PCtx memory x) {
        x.user = user;
        x.results = new ItemResult[](k);
        x.blocks = new PreviewBlock[](k + 3);
        uint256 cap = 4;
        while (cap < 4 * k) cap <<= 1; // hash-set capacity: power of two >= 4k
        x.seen = new bytes32[](cap);
        x.simMid = new uint256[](k);
        x.simEarly = new uint256[](k);
    }

    /// @dev Loop body of previewClaim
    function _previewItem(PCtx memory x, ClaimItem memory it, uint256 i) internal view {
        if (!_wellFormed(it)) {
            _block(x, uint8(BlockReason.INVALID_ITEM), i, 0);
            x.results[i].status = uint8(ItemStatus.NOTHING_OWED);
            return;
        }
        (Rec memory r, uint8 blk, bool sim, uint256 simE) = _previewRecord(x, it);
        if (blk != 0) {
            _block(x, blk, i, 0);
            x.results[i].status = uint8(ItemStatus.NOTHING_OWED);
            return;
        }
        if (it.kind == uint8(ItemKind.REFERRAL) && !x.pidRead) {
            x.pid = IAdmin(ADMIN).promoterId(x.user);
            x.pidRead = true;
        }
        Owed memory o = _owed(it, x.user, x.pid, r); // claim bits from storage
        if (o.notReady) {
            _block(x, uint8(BlockReason.ITEM_NOT_CLAIMABLE), i, 0);
            // status is the NOT_READY set by _owed; block reason ITEM_NOT_CLAIMABLE
            x.results[i].status = o.res.status;
            return;
        }
        if (o.status == uint8(ItemStatus.PAID)) {
            if (_seen(x.seen, keccak256(abi.encode(it.mid, it.kind, it.a, it.b)))) {
                // duplicate item in the same batch: ALREADY_CLAIMED, as claim would find the bit set
                o.res.status = uint8(ItemStatus.ALREADY_CLAIMED);
                o.res.stableAmt = 0;
                o.res.ethAmt = 0;
                o.res.unrigAmt = 0;
            } else {
                x.stableTotal += o.res.stableAmt;
                x.ethTotal += o.res.ethAmt;
                x.unrigTotal += o.res.unrigAmt;
                x.anyPaid = true;
                uint256 eIn = sim ? simE : o.earlyIn;
                _runAdd(x, o.d1, eIn, uint256(r.uB) + r.uC);
                _runAdd(x, o.d2, eIn, uint256(r.uB) + r.uC);
            }
        }
        x.results[i] = o.res;
    }

    /// @dev Builds the Receipt the same way claim does; two read-only queries for the USDC rail
    function _previewReceipt(PCtx memory x, PayOut calldata out) internal view returns (Receipt memory receipt) {
        receipt.stableTotal = x.stableTotal;
        receipt.ethTotal = x.ethTotal;
        receipt.unrigTotal = x.unrigTotal;
        receipt.earlyTotal = x.earlyTotal;
        receipt.asEth = out.convertEth && x.ethTotal > 0;
        if (out.convertStable && x.stableTotal > 0) {
            (receipt.usdcOut, receipt.stableDust) = IConverter(CONVERTER).quoteUsdcOut(x.stableTotal);
            uint8 rail = IConverter(CONVERTER).usdcOutStatus(x.user, x.stableTotal);
            if (rail != 0) _block(x, uint8(BlockReason.USDC_RAIL), 0, rail);
        }
    }

    /// @dev Record for preview: read from storage if settled; reused for consecutive items of the same market;
    /// otherwise computed in memory only. blk != 0 is the block reason
    /// sim = true: the market is not settled yet; simE is the earlyIn its inline settlement would book
    function _previewRecord(PCtx memory x, ClaimItem memory it)
        internal
        view
        returns (Rec memory r, uint8 blk, bool sim, uint256 simE)
    {
        Rec storage rs = rec[it.mid];
        if (rs.mode != 0) return (rs, 0, false, 0);
        if (x.lastSet && x.lastMid == it.mid) return (x.last, 0, x.lastSim, x.lastEarly);
        (uint8 st, uint8 result, uint8 src, uint40 lockAt) = IOutcome(OUTCOME).resolution(it.mid);
        if (st == uint8(Status.NONE)) return (r, uint8(BlockReason.MARKET_NOT_FOUND), false, 0);
        if (st == uint8(Status.OPEN) || st == uint8(Status.RESOLVING)) {
            return (r, uint8(BlockReason.ITEM_NOT_CLAIMABLE), false, 0);
        }
        Comp memory c = _compute(it.mid, st, result, src, lockAt);
        r = c.r;
        sim = true;
        simE = _simEarly(x, it.mid, c.o);
        x.last = r;
        x.lastMid = it.mid;
        x.lastSet = true;
        x.lastSim = true;
        x.lastEarly = simE;
    }

    /// @dev earlyIn that applySettlement would book for an unsettled market, in this batch's settlement order
    function _simEarly(PCtx memory x, uint256 mid, SettleOrder memory o) internal view returns (uint256 got) {
        for (uint256 j = 0; j < x.ns; ++j) {
            if (x.simMid[j] == mid) return x.simEarly[j];
        }
        uint256 ms = o.mintVault + o.mintTreasury + o.mintTeam;
        if (ms != 0) {
            if (!x.simInit) {
                address token = IMarkets(MARKETS).TOKEN();
                x.early = IUnrigToken(token).earlyRewards();
                x.simMinted = IUnrigToken(token).minted();
                x.simAllocated = IEarlyRewards(x.early).allocated();
                x.simInit = true;
            }
            got = IEarlyRewards(x.early).quoteAllocate(o.mintVault, ms, x.simMinted, x.simAllocated);
            x.simMinted += ms;
            x.simAllocated += got;
        }
        x.simMid[x.ns] = mid;
        x.simEarly[x.ns] = got;
        ++x.ns;
    }

    /// @dev Mirrors _push for one debit: a non-zero debit of another market starts a new run
    function _runAdd(PCtx memory x, Debit memory d, uint256 eIn, uint256 uIn) internal pure {
        if (d.amount == 0) return;
        if (!x.runSet || x.runMid != d.mid) {
            _flushRun(x);
            x.runSet = true;
            x.runMid = d.mid;
            x.runUnrigIn = uIn;
        }
        if (d.role >= uint8(Role.TRADER_UNRIG)) {
            // Only POSITION (OPTION mode), CREATOR_FEE and REFERRAL yield $UNRIG debits, and each carries its
            // market's earlyIn; BOND / CREATOR_BOND carry none, so they must not set it for the run
            x.runEarlyIn = eIn;
            x.runAcc[d.role - uint8(Role.TRADER_UNRIG)] += d.amount;
        }
    }

    /// @dev Same floor as Markets.payClaims, once per merged $UNRIG debit of the run
    function _flushRun(PCtx memory x) internal pure {
        if (x.runEarlyIn != 0 && x.runUnrigIn != 0) {
            for (uint256 k = 0; k < 3; ++k) {
                x.earlyTotal += x.runAcc[k] * x.runEarlyIn / x.runUnrigIn;
            }
        }
        delete x.runAcc;
    }

    function _block(PCtx memory x, uint8 reason, uint256 idx, uint8 rail) internal pure {
        x.blocks[x.nb] = PreviewBlock(reason, idx, rail);
        ++x.nb;
    }

    /// @dev Linear probing: returns true if key is already in the set; otherwise inserts it and returns false
    function _seen(bytes32[] memory tbl, bytes32 key) internal pure returns (bool) {
        uint256 mask = tbl.length - 1;
        uint256 i = uint256(key) & mask;
        while (true) {
            bytes32 v = tbl[i];
            if (v == bytes32(0)) {
                tbl[i] = key;
                return false;
            }
            if (v == key) return true;
            i = (i + 1) & mask;
        }
        return false;
    }

    // ----- entitlementOf -----

    /// @inheritdoc IClaims
    function entitlementOf(uint256 mid, address user) external view override returns (Entitlement memory en) {
        (Rec memory r,,) = _recordOf(mid);
        if (r.mode == 0) return en;
        ClaimItem memory it = ClaimItem(uint8(ItemKind.POSITION), mid, 0, 0);
        Ent memory e1 = _entitled(it, user, 0, r);
        it.kind = uint8(ItemKind.BOND);
        Ent memory e2 = _entitled(it, user, 0, r);
        it.kind = uint8(ItemKind.CREATOR_FEE);
        Ent memory e3 = _entitled(it, user, 0, r);
        en.mode = r.mode;
        en.principalPart = e1.principal;
        en.profitPart = e1.profit;
        en.unrigPart = e1.unrig;
        en.refund = e1.refund;
        en.bondPart = e2.bondHolder;
        en.creatorBondPart = e2.creatorBond;
        en.creatorFee = e3.cFee;
        en.creatorUnrig = e3.cUnrig;
        en.claimedBits = claimed[mid][user];
    }

    // ----- record -----

    function _recordOf(uint256 mid) internal view returns (Rec memory r, bool settled, uint8 st) {
        Rec storage rs = rec[mid];
        if (rs.mode != 0) return (rs, true, _statusOf(rs.mode));
        uint8 result;
        uint8 src;
        uint40 lockAt;
        (st, result, src, lockAt) = IOutcome(OUTCOME).resolution(mid);
        if (st == uint8(Status.LOCKED) || st == uint8(Status.GOV_FAILED)) {
            r = _compute(mid, st, result, src, lockAt).r;
        }
    }

    /// @inheritdoc ISettlement
    function record(uint256 mid) external view override returns (SettleRecord memory r, bool settled, uint8 status) {
        (Rec memory x, bool s, uint8 st) = _recordOf(mid);
        r = SettleRecord(x.mode, x.w, x.source, x.lockAt, x.Hu, x.uB, x.Gw, x.uC, x.D, x.Hf, x.cF);
        settled = s;
        status = st;
    }

    // ----- referralItems (paginated) -----

    /// @inheritdoc IClaims
    function referralItems(uint256 mid, address promoter, uint256 from, uint256 count)
        external
        view
        override
        returns (ReferralItem[] memory items, uint256 next)
    {
        if (count == 0) return (items, from);
        uint32 pid = IAdmin(ADMIN).promoterId(promoter);
        (Rec memory r,,) = _recordOf(mid);
        uint256 n = IMarkets(MARKETS).claimInputs(mid, promoter, uint8(InputKind.CREATOR), 0, 0).n;
        if (from >= n) return (items, 0);
        uint256 end = count > n - from ? n : from + count;
        next = end < n ? end : 0;
        items = new ReferralItem[](end - from);
        ClaimItem memory it = ClaimItem(uint8(ItemKind.REFERRAL), mid, 0, 0);
        uint256 bits = refClaimed[mid][pid];
        for (uint256 i = from; i < end; ++i) {
            it.a = i;
            Ent memory e = _entitled(it, promoter, pid, r);
            items[i - from] = ReferralItem(uint8(i), e.pFee, e.pUnrig, ((bits >> i) & 1) != 0);
        }
    }

    // ----- Raw getters -----

    /// @inheritdoc IClaims
    function claimedOf(uint256 mid, address user) external view override returns (uint8) {
        return claimed[mid][user];
    }

    /// @inheritdoc IClaims
    function positionClaimedOf(uint256 mid, address user, uint32 pid) external view override returns (bool) {
        return pid == 0 ? (claimed[mid][user] & 1) != 0 : positionClaimed[mid][user][pid];
    }

    /// @inheritdoc IClaims
    function referralClaimedOf(uint256 mid, uint32 pid) external view override returns (uint256) {
        return refClaimed[mid][pid];
    }
}
