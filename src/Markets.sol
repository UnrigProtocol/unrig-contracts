// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {IMarkets} from "./interfaces/IMarkets.sol";
import {IAdmin} from "./interfaces/IAdmin.sol";
import {IUnrigToken} from "./interfaces/IUnrigToken.sol";
import {IEarlyRewards} from "./interfaces/IEarlyRewards.sol";
import {IPriceOracle} from "./interfaces/IPriceOracle.sol";
import {IStakeLedger} from "./interfaces/IStaking.sol";
import {
    PayIn,
    PayOut,
    Record,
    Debit,
    Receipt,
    SettleOrder,
    SettleInputs,
    ClaimInputs,
    ExitIn,
    ExitOut,
    Role,
    Pool,
    InputKind,
    QuoteCode,
    CREATE_FEE as FEE_CONST,
    BOND as BOND_CONST
} from "./interfaces/UnrigTypes.sol";
import {
    MarketInfo,
    OptionInfo,
    PositionInfo,
    PromoterOptionInfo,
    WeightInfo,
    BondHead,
    BondOptionInfo
} from "./interfaces/LensTypes.sol";
import {
    MarketNotFound,
    InvalidOption,
    ZeroAmount,
    MarketNotActive,
    MarketEnded,
    MarketNotEnded,
    PrincipalCapacity,
    NetBelowMin,
    NoPosition,
    ExceedsPosition,
    OptionNeverUsed,
    AlreadyFinalized,
    MarketPoolShort,
    CreatorBondAlreadyBound,
    CreatorCannotReportVoid,
    AlreadyApplied,
    InvalidRole,
    OnlyFactory,
    OnlyOutcome,
    OnlySettlement,
    OnlyClaims,
    ZeroAddress,
    DecimalsNot18,
    ReserveMismatch
} from "./interfaces/UnrigErrors.sol";
import {PayoutLib} from "./lib/PayoutLib.sol";
import {FixedPointMathLib} from "./lib/FixedPointMathLib.sol";
// FixedPointMathLib is an unmodified copy of Solady FixedPointMathLib v0.1.26
// (commit acd959aa4bd04720d640bf4e6a5c71037510cc4b).
import {ExitMath} from "./lib/ExitMath.sol";
import {MarketAcc} from "./lib/MarketAcc.sol";

/// @dev Local minimal interface: the external ERC-20 decimals() view, used by the constructor check (not a type of
/// this system).
interface IERC20Decimals {
    function decimals() external view returns (uint8);
}

/// @title Markets
/// @notice Markets, unsplit layout: exit pricing is internal (ExitMath) and the structured views are in this contract.
/// @dev Its bytecode exceeds the EIP-170 size limit, so it is not deployed; MarketsSplit is the deployed form.
/// Markets and MarketsSplit keep the same storage layout, and every function present in both has the same
/// body except the constructor and _exitStep: a change to one must be made to the other in the same edit.
/// @custom:security-contact security@unrig.io
contract Markets is IMarkets {
    // ----- Source constants -----
    uint256 private constant CAP = 1 << 124; // a market's current total principal must stay < CAP
    uint256 private constant WAD = 1e18;
    /// keccak256("unrig.lock.markets"); written as a literal because inline assembly accepts only
    /// direct number constants
    uint256 private constant LOCK_SLOT = 0x524fc6a3e719f70c8aa9e9c25108545e6313df459ddff53d484d87ad780e795f;

    // ----- Storage layout -----
    // Identical in Markets and MarketsSplit. lib/MktSlots.sol hard-codes the top-level slot numbers of this
    // layout and the key path of each mapping, and LensMarkets hard-codes the slot index, byte offset and width
    // of each member it reads at its call sites: if the layout changes, the affected values in MktSlots and
    // LensMarkets must change in the same edit.
    /// Market mkt[mid], 12 slots
    struct Mkt {
        // slot 0: creator, assetIdx, n, startTime, endTime
        address creator;
        uint8 assetIdx;
        uint8 n;
        uint40 startTime;
        uint40 endTime;
        // slot 1: textHash
        bytes32 textHash;
        // slot 2: textLength, chunkCount, createdAt, bondEntries, usedCount, finalizedCount, earlyIn
        uint32 textLength;
        uint8 chunkCount;
        uint40 createdAt;
        uint64 bondEntries;
        uint8 usedCount;
        uint8 finalizedCount;
        // earlyIn: Early Rewards booked for this market by EarlyRewards.allocate; written once, in applySettlement
        uint96 earlyIn;
        // slot 3: totalPrincipal, penaltyPool
        uint128 totalPrincipal;
        uint128 penaltyPool;
        // slot 4: G, tG
        uint160 G;
        uint40 tG;
        // slots 5 to 8: efroz, efrozP, dTotal, pprom
        uint168 efroz;
        uint168 efrozP;
        uint168 dTotal;
        uint168 pprom;
        // slot 9: reserved, penaltyReserved, creatorBondBound, creatorBondOption, applied, hasPromo
        uint96 reserved;
        uint96 penaltyReserved;
        bool creatorBondBound;
        uint8 creatorBondOption;
        bool applied;
        bool hasPromo;
        // slot 10: optionPoolPaid, bondPaid
        uint128 optionPoolPaid;
        uint128 bondPaid;
        // slot 11: unrigIn, unrigPaid
        uint96 unrigIn;
        uint96 unrigPaid;
    }

    /// Option opt[mid][i], 5 slots. W and Wp hold at most 124 bits (bounded by CAP);
    /// solc has no uint124, so they are uint128 with the same packing
    struct Opt {
        // slot 0: T, tI, fin, used
        uint160 T;
        uint40 tI;
        bool fin;
        bool used;
        // slot 1: GI, bucket
        uint160 GI;
        uint96 bucket;
        // slot 2: W, Wp
        uint128 W;
        uint128 Wp;
        // slot 3: D
        uint256 D;
        // slot 4: Dp
        uint256 Dp;
    }

    /// Position pos[mid][user][i][pid], 2 slots. rsv0 is a reserved bit, always 0
    struct Pos {
        // slot 0: P, res, rsv0
        uint128 P;
        uint96 res;
        bool rsv0;
        // slot 1: D
        uint256 D;
    }

    /// Promoter aggregate promo[mid][i][pid], 3 slots
    struct Promo {
        // slot 0: Wr, rsv0
        uint128 Wr;
        bool rsv0;
        // slot 1: Sr
        uint256 Sr;
        // slot 2: Er
        uint168 Er;
    }

    /// @inheritdoc IMarkets
    uint256 public marketCount;
    mapping(uint256 => Mkt) private mkt;
    mapping(uint256 => address[]) private chunks;
    mapping(uint256 => mapping(uint8 => Opt)) private opt;
    mapping(uint256 => mapping(address => mapping(uint8 => mapping(uint32 => Pos)))) private pos;
    mapping(uint256 => mapping(uint8 => mapping(uint32 => Promo))) private promo;
    /// Per user per market um[mid][user]: netOwed, 128 bits (upper 128 bits unused)
    mapping(uint256 => mapping(address => uint128)) private um;
    /// Bond share counters
    mapping(uint256 => mapping(uint8 => uint64)) private bondShares;
    mapping(uint256 => mapping(address => mapping(uint8 => uint64))) private userBondShares;
    mapping(uint256 => mapping(address => uint64)) private userBondTotal;

    // ----- Constructor parameters -----
    /// @inheritdoc IMarkets
    address public immutable ADMIN;
    /// @inheritdoc IMarkets
    address public immutable FACTORY;
    /// @inheritdoc IMarkets
    address public immutable SETTLEMENT;
    /// @inheritdoc IMarkets
    address public immutable CLAIMS;
    /// @inheritdoc IMarkets
    address public immutable OUTCOME;
    /// @inheritdoc IMarkets
    address public immutable TOKEN;
    /// @inheritdoc IMarkets
    address public immutable ORACLE;
    /// @inheritdoc IMarkets
    address public immutable STAKING;
    /// @inheritdoc IMarkets
    address public immutable CONVERTER;
    /// @inheritdoc IMarkets
    address public immutable STABLE;
    /// @inheritdoc IMarkets
    address public immutable ETHLIKE;
    /// @inheritdoc IMarkets
    bool public immutable NATIVE_WRAP;
    /// EarlyRewards, read from Token.earlyRewards() in the constructor (both are fixed at deployment)
    address private immutable EARLY;

    /// @inheritdoc IMarkets
    function CREATE_FEE() external pure returns (uint256) {
        return FEE_CONST;
    }

    /// @inheritdoc IMarkets
    function BOND() external pure returns (uint256) {
        return BOND_CONST;
    }

    /// @dev Reads EarlyRewards from Token.earlyRewards() and checks that the stable asset, the ETH-like asset
    /// and the token have 18 decimals. Emits no events. There is no zero-address check.
    /// Reverts: DecimalsNot18 for the first of stable_, ethlike_, token_ whose decimals() is not 18. If token_,
    /// stable_ or ethlike_ is not a contract, the earlyRewards() or decimals() call reverts without error data.
    /// @param admin_ This version's Admin; immutable.
    /// @param factory_ This version's MarketFactory, the only caller of registerMarket; immutable.
    /// @param settlement_ This version's Settlement, the only caller of applySettlement; immutable.
    /// @param claims_ This version's claims contract, the only caller of payClaims; immutable.
    /// @param outcome_ This version's Outcome, the only caller of depositBond and bindCreatorBond; immutable.
    /// @param token_ The $UNRIG token; immutable.
    /// @param oracle_ The price oracle used to size minting reservations of ETH-like buy-ins; immutable.
    /// @param staking_ The contract that holds the dividend assets and implements inject; immutable.
    /// @param converter_ The Converter used for USDC and ETH pay-ins and payouts; immutable.
    /// @param stable_ The stable asset (18 decimals); immutable.
    /// @param ethlike_ The ETH-like asset (18 decimals); immutable.
    /// @param nativeWrap_ Whether ETH-like buy-ins are paid in native ETH and wrapped; immutable.
    constructor(
        address admin_,
        address factory_,
        address settlement_,
        address claims_,
        address outcome_,
        address token_,
        address oracle_,
        address staking_,
        address converter_,
        address stable_,
        address ethlike_,
        bool nativeWrap_
    ) {
        ADMIN = admin_;
        FACTORY = factory_;
        SETTLEMENT = settlement_;
        CLAIMS = claims_;
        OUTCOME = outcome_;
        TOKEN = token_;
        ORACLE = oracle_;
        STAKING = staking_;
        CONVERTER = converter_;
        STABLE = stable_;
        ETHLIKE = ethlike_;
        NATIVE_WRAP = nativeWrap_;
        EARLY = IUnrigToken(token_).earlyRewards();
        if (IERC20Decimals(stable_).decimals() != 18) revert DecimalsNot18(stable_);
        if (IERC20Decimals(ethlike_).decimals() != 18) revert DecimalsNot18(ethlike_);
        if (IERC20Decimals(token_).decimals() != 18) revert DecimalsNot18(token_);
    }

    /// @dev Reentrancy lock in transient storage; reverts with Reentrant() (selector 0xed3ba6a6)
    modifier nonReentrant() {
        assembly ("memory-safe") {
            if tload(LOCK_SLOT) {
                mstore(0x00, 0xed3ba6a6)
                revert(0x1c, 0x04)
            }
            tstore(LOCK_SLOT, 1)
        }
        _;
        assembly ("memory-safe") { tstore(LOCK_SLOT, 0) }
    }

    // ----- The two accumulators -----
    /// @dev Current value of G (shared by views and state-changing paths)
    function _gAt(uint256 g, uint40 tG, uint256 p, uint40 t) private pure returns (uint256) {
        return MarketAcc.gAt(g, tG, p, t);
    }

    /// @dev Current value of T; the increment is clamped at zero.
    /// When t == tI and G > GI, inc = 0 <= G - GI, so T is unchanged, matching _syncOption
    function _tAt(uint256 tv, uint40 tI, uint256 gi, uint256 w, uint256 g, uint40 t) private pure returns (uint256) {
        return MarketAcc.tAt(tv, tI, gi, w, g, t);
    }

    function _syncGlobal(Mkt storage m, uint40 t) private {
        uint40 tG = m.tG;
        if (t > tG) {
            uint256 g = _gAt(m.G, tG, m.totalPrincipal, t);
            m.G = uint160(g);
            m.tG = t;
        }
    }

    function _syncOption(Opt storage o, uint256 g, uint40 t) private {
        uint40 tI = o.tI;
        uint256 gi = o.GI;
        if (t > tI) {
            uint256 tv = _tAt(o.T, tI, gi, o.W, g, t);
            o.T = uint160(tv);
            o.tI = t;
        }
        if (g != gi) o.GI = uint160(g);
    }

    /// @dev t = min(block.timestamp, endTime): accumulation stops when the market ends
    /// (WP Ch.1, "1.1 Risk Duration Integral (T_acc)"; WP Ch.2)
    function _clamp(uint40 endTime) private view returns (uint40) {
        return MarketAcc.clamp(endTime);
    }

    function _asset(uint8 assetIdx) private view returns (address) {
        return assetIdx == 0 ? STABLE : ETHLIKE;
    }

    // ----- Exit pricing (internal pure) -----
    function _exitStep(ExitIn memory x) private pure returns (ExitOut memory r) {
        // The formula lives in ExitMath, the single source shared with MarketMath and LensMarkets.
        return ExitMath.exitStep(x);
    }

    // ----- Shared helpers -----
    function _exitIn(Mkt storage m, Opt storage o, Pos storage q, uint256 h) private view returns (ExitIn memory x) {
        x.W = o.W;
        x.M = m.totalPrincipal;
        x.h = h;
        x.pp = q.P;
        x.res = q.res;
    }

    /// @dev Buy-in preconditions, returned as a QuoteCode value
    function _buyInCheck(uint256 mid, uint8 i, uint256 amount) private view returns (uint8) {
        Mkt storage m = mkt[mid];
        if (m.creator == address(0)) return uint8(QuoteCode.MARKET_NOT_FOUND);
        if (!(block.timestamp >= m.startTime && block.timestamp < m.endTime)) {
            return uint8(QuoteCode.NOT_ACTIVE);
        }
        if (i >= m.n) return uint8(QuoteCode.INVALID_OPTION);
        if (amount == 0) return uint8(QuoteCode.ZERO_AMOUNT);
        if (uint256(m.totalPrincipal) + amount >= CAP) return uint8(QuoteCode.CAPACITY);
        return uint8(QuoteCode.OK);
    }

    /// @dev Exit preconditions, returned as a QuoteCode value. Check order: MARKET_NOT_FOUND, MARKET_ENDED,
    /// INVALID_OPTION, NO_POSITION, ZERO_AMOUNT, EXCEEDS_POSITION
    function _exitCheck(uint256 mid, address user, uint8 i, uint32 pid, uint256 h) private view returns (uint8) {
        Mkt storage m = mkt[mid];
        if (m.creator == address(0)) return uint8(QuoteCode.MARKET_NOT_FOUND);
        if (block.timestamp >= m.endTime) return uint8(QuoteCode.MARKET_ENDED);
        if (i >= m.n) return uint8(QuoteCode.INVALID_OPTION);
        uint256 pp = pos[mid][user][i][pid].P;
        if (pp == 0) return uint8(QuoteCode.NO_POSITION);
        if (h == 0) return uint8(QuoteCode.ZERO_AMOUNT);
        if (h > pp) return uint8(QuoteCode.EXCEEDS_POSITION);
        return uint8(QuoteCode.OK);
    }

    // ----- Buy-in -----
    /// @inheritdoc IMarkets
    function buyIn(uint256 mid, uint8 i, uint256 amount, address promoter, PayIn payIn) external payable nonReentrant {
        // 1 Preconditions (check order = error priority)
        uint32 pid = IAdmin(ADMIN).promoterId(promoter); // promoter id; 0 if not registered
        uint8 assetIdx = _buyInGuard(mid, i, amount);
        // A promoter that is the buyer counts as no promoter (by design, see known issues); WP Ch.7: attribution
        if (pid != 0 && promoter == msg.sender) pid = 0;
        // 2 Price (staticcall, before any state write); 3 Reserve minting quota (capped at the global
        // available quota; a shortfall does not revert)
        uint256 req = 10 * _usd(assetIdx, amount); // WP Ch.6, "Total Supply and Issuance"
        uint256 got = req != 0 ? IUnrigToken(TOKEN).reserve(req) : 0;
        // 4 Advance accumulators + 5 write all state (a buy-in makes no pricing call)
        uint256 tv = _buyInWrite(mid, i, pid, amount, got);
        // 6 Event
        emit BoughtIn(mid, msg.sender, i, pid != 0 ? promoter : address(0), amount, tv, req, got);
        // 7 Funds (last step)
        PayoutLib.collect(CONVERTER, STABLE, ETHLIKE, NATIVE_WRAP, msg.sender, amount, payIn, assetIdx != 0, msg.value);
    }

    function _buyInGuard(uint256 mid, uint8 i, uint256 amount) private view returns (uint8 assetIdx) {
        Mkt storage m = mkt[mid];
        if (m.creator == address(0)) revert MarketNotFound(mid);
        uint40 st = m.startTime;
        uint40 en = m.endTime;
        if (!(block.timestamp >= st && block.timestamp < en)) revert MarketNotActive(mid, st, en);
        if (i >= m.n) revert InvalidOption();
        if (amount == 0) revert ZeroAmount();
        uint256 tp = m.totalPrincipal;
        if (tp + amount >= CAP) revert PrincipalCapacity(tp, amount);
        assetIdx = m.assetIdx;
    }

    /// @dev Buy-in steps 4 and 5: advance both accumulators and write the position, option and market records
    /// (split out only to stay within the legacy codegen's 16-slot stack limit)
    function _buyInWrite(uint256 mid, uint8 i, uint32 pid, uint256 amount, uint256 got) private returns (uint256 tv) {
        Mkt storage m = mkt[mid];
        uint40 t = uint40(block.timestamp); // < endTime, no clamp needed
        _syncGlobal(m, t);
        Opt storage o = opt[mid][i];
        _syncOption(o, m.G, t);
        tv = o.T;
        if (!o.used) {
            // first buy-in on this option
            o.used = true;
            m.usedCount += 1;
        }
        uint256 aT = amount * tv;
        {
            Pos storage q = pos[mid][msg.sender][i][pid];
            q.P = uint128(uint256(q.P) + amount);
            q.D += aT;
            if (got != 0) q.res = uint96(uint256(q.res) + got);
        }
        o.W = uint128(uint256(o.W) + amount);
        o.D += aT;
        m.totalPrincipal = uint128(uint256(m.totalPrincipal) + amount);
        um[mid][msg.sender] = uint128(uint256(um[mid][msg.sender]) + amount);
        if (pid != 0) {
            Promo storage pr = promo[mid][i][pid];
            pr.Wr = uint128(uint256(pr.Wr) + amount);
            pr.Sr += aT;
            o.Wp = uint128(uint256(o.Wp) + amount);
            o.Dp += aT;
            if (!m.hasPromo) m.hasPromo = true;
        }
        if (got != 0) {
            o.bucket = uint96(uint256(o.bucket) + got);
            m.reserved = uint96(uint256(m.reserved) + got);
        }
    }

    // ----- Exit -----
    /// @inheritdoc IMarkets
    function exit(uint256 mid, uint8 i, uint32 pid, uint256 h, uint256 minNet, PayOut calldata out)
        external
        nonReentrant
    {
        uint256 pp = _exitGuard(mid, i, pid, h); // 1 Preconditions
        ExitOut memory r = _exitAdvance(mid, i, pid, h); // 2 Advance + 3 price
        if (minNet != 0 && r.net < minNet) revert NetBelowMin(r.net, minNet); // 4 minNet check
        uint256 froz = _exitWrite(mid, i, pid, h, pp, r); // 5 Bookkeeping + 6 write all state
        if (r.released != 0) IUnrigToken(TOKEN).release(r.released); // 7 Release reservation
        emit Exit(mid, msg.sender, i, pid, h, r.penalty, r.net, froz, r.released); // 8
        if (r.net != 0) _exitPay(mid, r.net, out); // 9 Funds (last step)
    }

    function _exitGuard(uint256 mid, uint8 i, uint32 pid, uint256 h) private view returns (uint256 pp) {
        Mkt storage m = mkt[mid];
        if (m.creator == address(0)) revert MarketNotFound(mid);
        uint40 en = m.endTime;
        if (block.timestamp >= en) revert MarketEnded(mid, en);
        if (i >= m.n) revert InvalidOption();
        pp = pos[mid][msg.sender][i][pid].P;
        if (pp == 0) revert NoPosition(mid, i, pid);
        if (h == 0) revert ZeroAmount();
        if (h > pp) revert ExceedsPosition(mid, i, pid, h, pp);
    }

    function _exitAdvance(uint256 mid, uint8 i, uint32 pid, uint256 h) private returns (ExitOut memory) {
        Mkt storage m = mkt[mid];
        uint40 t = uint40(block.timestamp); // < endTime, no clamp needed
        _syncGlobal(m, t);
        Opt storage o = opt[mid][i];
        _syncOption(o, m.G, t);
        return _exitStep(_exitIn(m, o, pos[mid][msg.sender][i][pid], h));
    }

    /// @dev Exit steps 5 and 6: bookkeeping and all state writes
    /// (split out only to stay within the legacy codegen's 16-slot stack limit)
    function _exitWrite(uint256 mid, uint8 i, uint32 pid, uint256 h, uint256 pp, ExitOut memory r)
        private
        returns (uint256 froz)
    {
        Opt storage o = opt[mid][i];
        Pos storage q = pos[mid][msg.sender][i][pid];
        uint256 dD;
        {
            uint256 d = q.D;
            uint256 dn = FixedPointMathLib.fullMulDiv(d, pp - h, pp); // must use a 512-bit intermediate
            dD = d - dn;
            uint256 ht = h * uint256(o.T);
            froz = ht > dD ? ht - dD : 0;
            q.D = dn;
            q.P = uint128(pp - h);
        }
        {
            uint256 res = q.res;
            if (res != r.keep) {
                o.bucket = uint96(uint256(o.bucket) - (res - r.keep));
                q.res = uint96(r.keep);
            }
        }
        o.W = uint128(uint256(o.W) - h);
        o.D -= dD;
        if (pid != 0) _exitPromo(mid, i, pid, h, dD, froz);
        _exitMkt(mid, h, froz, r);
    }

    function _exitPromo(uint256 mid, uint8 i, uint32 pid, uint256 h, uint256 dD, uint256 froz) private {
        Promo storage pr = promo[mid][i][pid];
        pr.Wr = uint128(uint256(pr.Wr) - h);
        pr.Sr -= dD;
        pr.Er = uint168(uint256(pr.Er) + froz);
        Opt storage o = opt[mid][i];
        o.Wp = uint128(uint256(o.Wp) - h);
        o.Dp -= dD;
        mkt[mid].efrozP = uint168(uint256(mkt[mid].efrozP) + froz);
    }

    function _exitMkt(uint256 mid, uint256 h, uint256 froz, ExitOut memory r) private {
        Mkt storage m = mkt[mid];
        m.totalPrincipal = uint128(uint256(m.totalPrincipal) - h);
        m.efroz = uint168(uint256(m.efroz) + froz);
        m.penaltyPool = uint128(uint256(m.penaltyPool) + r.penalty);
        if (r.penR != 0) m.penaltyReserved = uint96(uint256(m.penaltyReserved) + r.penR);
        if (r.released != 0) m.reserved = uint96(uint256(m.reserved) - r.released);
        um[mid][msg.sender] = uint128(uint256(um[mid][msg.sender]) - r.net);
    }

    function _exitPay(uint256 mid, uint256 net, PayOut calldata out) private {
        uint8 ai = mkt[mid].assetIdx;
        address a = _asset(ai);
        emit Paid(mid, msg.sender, uint8(Role.EXITER), a, net);
        PayoutLib.pay(CONVERTER, STABLE, ETHLIKE, msg.sender, ai == 0 ? net : 0, ai == 0 ? 0 : net, out);
    }

    // ----- Option finalization -----
    /// @inheritdoc IMarkets
    function finalizeOption(uint256 mid, uint8 i) external nonReentrant {
        Mkt storage m = mkt[mid];
        uint40 en = m.endTime;
        if (m.creator == address(0)) revert MarketNotFound(mid);
        if (i >= m.n) revert InvalidOption();
        if (block.timestamp < en) revert MarketNotEnded(mid);
        Opt storage o = opt[mid][i];
        if (!o.used) revert OptionNeverUsed(mid, i);
        if (o.fin) revert AlreadyFinalized(mid, i);
        _syncGlobal(m, en);
        _syncOption(o, m.G, en);
        o.fin = true;
        m.finalizedCount += 1;
        uint256 tv = o.T;
        uint256 wAll = uint256(o.W) * tv - o.D;
        uint256 wPromo = uint256(o.Wp) * tv - o.Dp;
        m.dTotal = uint168(uint256(m.dTotal) + wAll);
        m.pprom = uint168(uint256(m.pprom) + wPromo);
        emit OptionFinalized(mid, i, tv, wAll, wPromo);
    }

    // ----- Market registration -----
    /// @inheritdoc IMarkets
    function registerMarket(Record calldata r, PayIn payIn) external nonReentrant returns (uint256 mid) {
        if (msg.sender != FACTORY) revert OnlyFactory();
        address tr = IAdmin(ADMIN).treasury();
        mid = ++marketCount;
        Mkt storage m = mkt[mid];
        m.creator = r.creator;
        m.assetIdx = r.assetIdx;
        m.n = r.n;
        m.startTime = r.startTime;
        m.endTime = r.endTime;
        m.textHash = r.textHash;
        m.textLength = r.textLength;
        m.chunkCount = uint8(r.chunks.length);
        m.createdAt = uint40(block.timestamp);
        m.bondEntries = 1; // the creator's bond (WP Ch.4, "Creator Exclusive Reporting Period (0 – 12 hours)")
        address[] storage cs = chunks[mid];
        for (uint256 k; k < r.chunks.length; ++k) {
            cs.push(r.chunks[k]);
        }
        emit MarketRegistered(mid, r.creator, _asset(r.assetIdx), r.startTime, r.endTime, r.n, r.textHash, r.textLength);
        emit Paid(mid, tr, uint8(Role.CREATE_FEE), STABLE, FEE_CONST);
        PayoutLib.collect(CONVERTER, STABLE, ETHLIKE, NATIVE_WRAP, r.creator, FEE_CONST + BOND_CONST, payIn, false, 0);
        PayoutLib.send(STABLE, tr, FEE_CONST);
    }

    // ----- Bond accounting -----
    /// @inheritdoc IMarkets
    function depositBond(uint256 mid, address owner, uint8 option, PayIn payIn) external nonReentrant {
        if (msg.sender != OUTCOME) revert OnlyOutcome();
        Mkt storage m = mkt[mid];
        if (m.creator == address(0)) revert MarketNotFound(mid);
        if (option > m.n) revert InvalidOption();
        if (owner == address(0)) revert ZeroAddress();
        m.bondEntries += 1;
        bondShares[mid][option] += 1;
        userBondShares[mid][owner][option] += 1;
        userBondTotal[mid][owner] += 1;
        emit BondDeposited(mid, owner, option);
        PayoutLib.collect(CONVERTER, STABLE, ETHLIKE, NATIVE_WRAP, owner, BOND_CONST, payIn, false, 0);
    }

    /// @inheritdoc IMarkets
    function bindCreatorBond(uint256 mid, uint8 option) external nonReentrant {
        if (msg.sender != OUTCOME) revert OnlyOutcome();
        Mkt storage m = mkt[mid];
        if (m.creatorBondBound) revert CreatorBondAlreadyBound(mid);
        if (option >= m.n) revert CreatorCannotReportVoid();
        m.creatorBondBound = true;
        m.creatorBondOption = option;
        bondShares[mid][option] += 1;
        emit CreatorBondBound(mid, option);
    }

    // ----- Settlement execution -----
    /// @inheritdoc IMarkets
    function applySettlement(uint256 mid, SettleOrder calldata o) external nonReentrant {
        if (msg.sender != SETTLEMENT) revert OnlySettlement();
        Mkt storage m = mkt[mid];
        if (m.applied) revert AlreadyApplied(mid);
        uint256 r = m.reserved;
        {
            uint256 optionPoolPaid_ = uint256(m.optionPoolPaid) + o.stake + o.treasury + o.zeroWinnerRest;
            if (optionPoolPaid_ > uint256(m.totalPrincipal) + m.penaltyPool) {
                revert MarketPoolShort(mid, uint8(Pool.OPTION));
            }
            uint256 bondPaid_ = uint256(m.bondPaid) + o.bondToTreasury + o.creatorBondToTreasury;
            if (bondPaid_ > uint256(m.bondEntries) * BOND_CONST) {
                revert MarketPoolShort(mid, uint8(Pool.BOND));
            }
            uint256 mintSum = o.mintVault + o.mintTreasury + o.mintTeam;
            if (mintSum > r) revert ReserveMismatch(mintSum, r, r);
            m.optionPoolPaid = uint128(optionPoolPaid_);
            m.bondPaid = uint128(bondPaid_);
        }
        m.applied = true;
        m.reserved = 0;
        m.penaltyReserved = 0;
        m.unrigIn = uint96(o.mintVault);
        address tr = IAdmin(ADMIN).treasury();
        address tm = IAdmin(ADMIN).team();
        if (r != 0) {
            IUnrigToken(TOKEN).releaseAndMint(r, [address(this), tr, tm], [o.mintVault, o.mintTreasury, o.mintTeam]);
            uint256 ms = o.mintVault + o.mintTreasury + o.mintTeam;
            // Early Rewards for this market, booked right after its mint (never reverts for this effective minter)
            if (ms != 0) m.earlyIn = uint96(IEarlyRewards(EARLY).allocate(o.mintVault, ms));
        }
        address a = _asset(m.assetIdx);
        if (o.treasury != 0) {
            PayoutLib.send(a, tr, o.treasury);
            emit Paid(mid, tr, uint8(Role.TREASURY), a, o.treasury);
        }
        if (o.zeroWinnerRest != 0) {
            PayoutLib.send(a, tr, o.zeroWinnerRest);
            emit Paid(mid, tr, uint8(Role.ZERO_WINNER_REST), a, o.zeroWinnerRest);
        }
        if (o.bondToTreasury != 0) {
            PayoutLib.send(STABLE, tr, o.bondToTreasury);
            emit Paid(mid, tr, uint8(Role.BOND_FORFEIT), STABLE, o.bondToTreasury);
        }
        if (o.creatorBondToTreasury != 0) {
            PayoutLib.send(STABLE, tr, o.creatorBondToTreasury);
            emit Paid(mid, tr, uint8(Role.CREATOR_BOND_FORFEIT), STABLE, o.creatorBondToTreasury);
        }
        if (o.stake != 0) {
            PayoutLib.send(a, STAKING, o.stake);
            emit Paid(mid, STAKING, uint8(Role.STAKING), a, o.stake);
            IStakeLedger(STAKING).inject(a); // no call between the transfer and inject()
        }
    }

    // ----- Claim payouts -----
    /// @inheritdoc IMarkets
    function payClaims(address user, Debit[] calldata debits, PayOut calldata out)
        external
        nonReentrant
        returns (Receipt memory rc)
    {
        if (msg.sender != CLAIMS) revert OnlyClaims();
        uint256 stableSum;
        uint256 ethSum;
        uint256 unrigSum;
        uint256 earlySum;
        for (uint256 j; j < debits.length; ++j) {
            Debit calldata d = debits[j];
            if (d.amount == 0) continue;
            uint8 role = d.role;
            if (role < 1 || role > 9) revert InvalidRole(role);
            Mkt storage m = mkt[d.mid];
            if (role <= 2 || role == 5 || role == 6) {
                uint256 paid = uint256(m.optionPoolPaid) + d.amount;
                if (paid > uint256(m.totalPrincipal) + m.penaltyPool) {
                    revert MarketPoolShort(d.mid, uint8(Pool.OPTION));
                }
                m.optionPoolPaid = uint128(paid);
                address a = _asset(m.assetIdx);
                if (m.assetIdx == 0) stableSum += d.amount;
                else ethSum += d.amount;
                emit Paid(d.mid, user, role, a, d.amount);
            } else if (role <= 4) {
                uint256 paid = uint256(m.bondPaid) + d.amount;
                if (paid > uint256(m.bondEntries) * BOND_CONST) {
                    revert MarketPoolShort(d.mid, uint8(Pool.BOND));
                }
                m.bondPaid = uint128(paid);
                stableSum += d.amount;
                emit Paid(d.mid, user, role, STABLE, d.amount);
            } else {
                uint256 paid = uint256(m.unrigPaid) + d.amount;
                if (paid > m.unrigIn) revert MarketPoolShort(d.mid, uint8(Pool.UNRIG));
                m.unrigPaid = uint96(paid);
                unrigSum += d.amount;
                uint256 eIn = m.earlyIn;
                // Early Rewards share of this $UNRIG debit, floored; paid <= unrigIn, so unrigIn != 0 here
                if (eIn != 0) earlySum += d.amount * eIn / m.unrigIn;
                emit Paid(d.mid, user, role, TOKEN, d.amount);
            }
        }
        if (unrigSum != 0) PayoutLib.send(TOKEN, user, unrigSum);
        if (earlySum != 0) rc.earlyTotal = IEarlyRewards(EARLY).credit(user, earlySum);
        (uint256 usdcOut, uint256 dust) = PayoutLib.pay(CONVERTER, STABLE, ETHLIKE, user, stableSum, ethSum, out);
        rc.stableTotal = stableSum;
        rc.usdcOut = usdcOut;
        rc.stableDust = dust;
        rc.ethTotal = ethSum;
        rc.asEth = out.convertEth && ethSum > 0;
        rc.unrigTotal = unrigSum;
    }

    // ----- Views (callable in any state, never revert; T and G are synced to min(now, endTime)) -----
    function _gNow(Mkt storage m) private view returns (uint256 g, uint40 t) {
        t = _clamp(m.endTime);
        g = _gAt(m.G, m.tG, m.totalPrincipal, t);
    }

    function _tNow(Mkt storage m, Opt storage o) private view returns (uint256) {
        (uint256 g, uint40 t) = _gNow(m);
        return _tAt(o.T, o.tI, o.GI, o.W, g, t);
    }

    /// @dev T of option i synced to min(now, endTime); a separate function to reduce the caller's stack use
    function _snapAt(uint256 mid, uint8 i) private view returns (uint256) {
        return _tNow(mkt[mid], opt[mid][i]);
    }

    function _usd(uint8 assetIdx, uint256 amount) private view returns (uint256) {
        return assetIdx == 0 ? amount : IPriceOracle(ORACLE).ethUsdValue(amount);
    }

    /// @inheritdoc IMarkets
    function brief(uint256 mid) external view returns (address creator, uint40 endTime, uint8 n, uint40 startTime) {
        Mkt storage m = mkt[mid];
        return (m.creator, m.endTime, m.n, m.startTime);
    }

    /// @inheritdoc IMarkets
    function textRef(uint256 mid) external view returns (bytes32 textHash, uint32 length, address[] memory cs) {
        Mkt storage m = mkt[mid];
        return (m.textHash, m.textLength, chunks[mid]);
    }

    /// @inheritdoc IMarkets
    function marketText(uint256 mid) external view returns (bytes memory) {
        address[] storage cs = chunks[mid];
        uint256 nc = cs.length;
        uint256 total;
        for (uint256 k; k < nc; ++k) {
            address c = cs[k];
            uint256 sz;
            assembly { sz := extcodesize(c) }
            total += sz - 1;
        }
        bytes memory b = new bytes(total);
        uint256 off;
        for (uint256 k; k < nc; ++k) {
            address c = cs[k];
            uint256 sz;
            assembly { sz := extcodesize(c) }
            sz -= 1;
            assembly { extcodecopy(c, add(add(b, 0x20), off), 1, sz) }
            off += sz;
        }
        return b;
    }

    /// @inheritdoc IMarkets
    function settleInputs(uint256 mid, uint8 w) external view returns (SettleInputs memory s) {
        Mkt storage m = mkt[mid];
        s.n = m.n;
        s.endTime = m.endTime;
        s.totalPrincipal = m.totalPrincipal;
        s.penaltyPool = m.penaltyPool;
        s.reserved = m.reserved;
        s.bondEntries = m.bondEntries;
        s.bondSharesW = bondShares[mid][w];
        if (w < m.n) {
            Opt storage o = opt[mid][w];
            s.wPrincipal = o.W;
            s.wWeight = uint256(o.W) * _tNow(m, o) - o.D;
            s.wBucket = o.bucket;
        }
        s.finalizedReady = m.finalizedCount == m.usedCount;
    }

    /// @inheritdoc IMarkets
    /// @custom:impl Claim inputs: reads only the slots the given kind needs, other fields are 0;
    /// out-of-range keys read as 0 and do not revert
    function claimInputs(uint256 mid, address user, uint8 kind, uint8 key, uint32 pid)
        external
        view
        returns (ClaimInputs memory c)
    {
        Mkt storage m = mkt[mid];
        c.creator = m.creator;
        c.assetIdx = m.assetIdx;
        c.n = m.n;
        c.endTime = m.endTime;
        if (kind == uint8(InputKind.POSITION_WIN)) {
            if (key < m.n) {
                Pos storage q = pos[mid][user][key][pid];
                uint256 p = q.P;
                c.posPrincipal = p;
                uint256 tv = _tNow(m, opt[mid][key]);
                uint256 raw = p * tv;
                uint256 d = q.D;
                c.posWeight = raw > d ? raw - d : 0;
            }
            c.earlyIn = m.earlyIn;
        } else if (kind == uint8(InputKind.REFUND)) {
            c.netOwed = um[mid][user];
        } else if (kind == uint8(InputKind.BOND)) {
            if (key <= m.n) {
                c.bondEntries = m.bondEntries;
                c.bondSharesKey = bondShares[mid][key];
                c.userBondShares = userBondShares[mid][user][key];
            }
            c.userBondTotal = userBondTotal[mid][user];
            c.creatorBondBound = m.creatorBondBound;
            c.creatorBondOption = m.creatorBondOption;
        } else if (kind == uint8(InputKind.CREATOR)) {
            c.hasPromo = m.hasPromo;
            c.finalizedReady = m.finalizedCount == m.usedCount;
            c.promoDen = uint256(m.dTotal) + m.efroz;
            c.promoNum = uint256(m.pprom) + m.efrozP;
            c.earlyIn = m.earlyIn;
        } else if (kind == uint8(InputKind.REFERRAL)) {
            c.finalizedReady = m.finalizedCount == m.usedCount;
            c.promoDen = uint256(m.dTotal) + m.efroz;
            if (key < m.n) {
                Promo storage pr = promo[mid][key][pid];
                uint256 tv = _tNow(m, opt[mid][key]);
                uint256 raw = uint256(pr.Wr) * tv;
                uint256 sr = pr.Sr;
                c.promoWeight = (raw > sr ? raw - sr : 0) + pr.Er;
            }
            c.earlyIn = m.earlyIn;
        }
    }

    // ----- Quotes (same computation as the state-changing paths) -----
    /// @inheritdoc IMarkets
    function quoteBuyIn(uint256 mid, uint8 i, uint256 amount)
        external
        view
        returns (uint8 code, uint256 snap, uint256 reserveRequested)
    {
        uint8 c = _buyInCheck(mid, i, amount);
        code = c;
        if (c != 0) return (code, 0, 0);
        reserveRequested = 10 * _usd(mkt[mid].assetIdx, amount);
        snap = _snapAt(mid, i);
    }

    /// @inheritdoc IMarkets
    function quoteExit(uint256 mid, address user, uint8 i, uint32 pid, uint256 h)
        external
        view
        returns (uint8 code, uint256 penalty, uint256 net, uint256 released)
    {
        uint8 c = _exitCheck(mid, user, i, pid, h);
        code = c;
        if (c != 0) return (code, 0, 0, 0);
        ExitOut memory r = _quoteStep(mid, user, i, pid, h);
        return (code, r.penalty, r.net, r.released);
    }

    /// @dev Same input assembly and code as exit step 3; a separate function to reduce quoteExit's stack use
    function _quoteStep(uint256 mid, address user, uint8 i, uint32 pid, uint256 h)
        private
        view
        returns (ExitOut memory)
    {
        return _exitStep(_exitIn(mkt[mid], opt[mid][i], pos[mid][user][i][pid], h));
    }

    // ----- Structured views -----
    /// @inheritdoc IMarkets
    function marketView(uint256 mid) external view returns (MarketInfo memory v) {
        Mkt storage m = mkt[mid];
        v.mid = mid;
        v.creator = m.creator;
        v.asset = _asset(m.assetIdx);
        v.assetIdx = m.assetIdx;
        v.n = m.n;
        v.startTime = m.startTime;
        v.endTime = m.endTime;
        v.createdAt = m.createdAt;
        v.textHash = m.textHash;
        v.textLength = m.textLength;
        v.chunkCount = m.chunkCount;
        v.totalPrincipal = m.totalPrincipal;
        v.penaltyPool = m.penaltyPool;
        v.bondEntries = m.bondEntries;
        v.creatorBondBound = m.creatorBondBound;
        v.creatorBondOption = m.creatorBondOption;
        v.reserved = m.reserved;
        v.penaltyReserved = m.penaltyReserved;
        v.applied = m.applied;
        v.optionPoolPaid = m.optionPoolPaid;
        v.bondPaid = m.bondPaid;
        v.unrigIn = m.unrigIn;
        v.unrigPaid = m.unrigPaid;
        (uint256 g, uint40 t) = _gNow(m);
        v.M = m.totalPrincipal;
        v.G = g;
        v.tG = t;
        v.efroz = m.efroz;
        v.efrozP = m.efrozP;
        v.promoDen = uint256(m.dTotal) + m.efroz;
        v.promoNum = uint256(m.pprom) + m.efrozP;
        v.usedCount = m.usedCount;
        v.finalizedCount = m.finalizedCount;
        v.finalizedReady = m.finalizedCount == m.usedCount;
    }

    /// @inheritdoc IMarkets
    function optionView(uint256 mid, uint8 i) external view returns (OptionInfo memory v) {
        Mkt storage m = mkt[mid];
        Opt storage o = opt[mid][i];
        (uint256 g, uint40 t) = _gNow(m);
        uint256 tv = _tAt(o.T, o.tI, o.GI, o.W, g, t);
        v.option = i;
        v.W = o.W;
        v.Wp = o.Wp;
        v.T = tv;
        v.tI = t;
        v.GI = g;
        v.D = o.D;
        v.Dp = o.Dp;
        v.bucket = o.bucket;
        v.used = o.used;
        v.finalized = o.fin;
        v.profitWeightTotal = uint256(o.W) * tv - o.D;
        v.promoWeightTotal = uint256(o.Wp) * tv - o.Dp;
    }

    /// @inheritdoc IMarkets
    function positionView(uint256 mid, address user, uint8 i, uint32 pid)
        external
        view
        returns (PositionInfo memory v)
    {
        Mkt storage m = mkt[mid];
        Pos storage q = pos[mid][user][i][pid];
        uint256 tv = _tNow(m, opt[mid][i]);
        uint256 p = q.P;
        uint256 d = q.D;
        v.option = i;
        v.pid = pid;
        v.promoter = pid == 0 ? address(0) : IAdmin(ADMIN).promoterAt(pid);
        v.P = p;
        v.D = d;
        v.claimed = false; // always false here; Lens fills it in
        v.res = q.res;
        uint256 raw = p * tv;
        v.profitWeight = raw > d ? raw - d : 0;
    }

    /// @inheritdoc IMarkets
    function userMarketView(uint256 mid, address user) external view returns (uint256 netOwed) {
        return um[mid][user];
    }

    /// @inheritdoc IMarkets
    function weightView(uint256 mid) external view returns (WeightInfo memory v) {
        Mkt storage m = mkt[mid];
        v.n = m.n;
        v.settled = m.applied;
        v.usedCount = m.usedCount;
        v.finalizedCount = m.finalizedCount;
        v.finalizedReady = m.finalizedCount == m.usedCount;
        v.promoDen = uint256(m.dTotal) + m.efroz;
        v.promoNum = uint256(m.pprom) + m.efrozP;
        // only Outcome knows the winner; Markets keeps no result state
        (uint8 status, uint8 result,,) = IOutcomeResolution(OUTCOME).resolution(mid);
        v.winner = status == 3 ? result : m.n;
        if (status == 3 && result < m.n) {
            Opt storage o = opt[mid][result];
            v.winnerWeight = uint256(o.W) * _tNow(m, o) - o.D;
        }
    }

    /// @inheritdoc IMarkets
    function bondHead(uint256 mid, address user) external view returns (BondHead memory v) {
        Mkt storage m = mkt[mid];
        v.bondEntries = m.bondEntries;
        v.userBondTotal = userBondTotal[mid][user];
        v.creatorBondBound = m.creatorBondBound;
        v.creatorBondOption = m.creatorBondOption;
    }

    /// @inheritdoc IMarkets
    function bondOption(uint256 mid, address user, uint8 o) external view returns (BondOptionInfo memory v) {
        v.option = o;
        v.bondShares = bondShares[mid][o];
        v.userBondShares = userBondShares[mid][user][o];
    }

    /// @inheritdoc IMarkets
    function promoterOption(uint256 mid, address promoter_, uint8 i)
        external
        view
        returns (PromoterOptionInfo memory v)
    {
        uint32 pid = IAdmin(ADMIN).promoterId(promoter_);
        v.option = i;
        v.pid = pid;
        v.promoter = promoter_;
        v.claimed = false; // always false here; Lens fills it in
        if (pid == 0) return v;
        Mkt storage m = mkt[mid];
        Promo storage pr = promo[mid][i][pid];
        v.Wr = pr.Wr;
        v.Sr = pr.Sr;
        v.Er = pr.Er;
        uint256 raw = uint256(pr.Wr) * _tNow(m, opt[mid][i]);
        uint256 sr = pr.Sr;
        v.weight = (raw > sr ? raw - sr : 0) + pr.Er;
    }

    // ----- Raw storage reads, identical to MarketsSplit.extsload -----
    // LensMarkets decodes slots read through extsload, so it works against both Markets and MarketsSplit.
    // The values Lens decodes must equal what the structured views of this contract compute.
    /// @notice Raw reads of the given storage slots, in order (not in IMarkets).
    /// @param slots The storage slot numbers.
    /// @return r The words stored at those slots.
    function extsload(bytes32[] calldata slots) external view returns (bytes32[] memory r) {
        uint256 k = slots.length;
        r = new bytes32[](k);
        for (uint256 j; j < k; ++j) {
            bytes32 sl = slots[j];
            bytes32 v;
            assembly { v := sload(sl) }
            r[j] = v;
        }
    }

    // ----- exitInputs: exit pricing inputs for LensMarkets.quoteExit (identical to MarketsSplit) -----
    //
    // LensMarkets.quoteExit treats x.h == 0 as "no quote". When _exitCheck fails, x is returned zeroed;
    // when it passes, h > 0, because _exitCheck maps h == 0 to ZERO_AMOUNT.
    /// @notice Exit pricing inputs for LensMarkets.quoteExit (not in IMarkets).
    /// @param mid The market id.
    /// @param user The position owner.
    /// @param i The option.
    /// @param pid The promoter id of the position key.
    /// @param h The principal to exit.
    /// @return code The precondition result (enum QuoteCode; 0 = OK).
    /// @return x The inputs of ExitMath.exitStep; zeroed when code != 0.
    function exitInputs(uint256 mid, address user, uint8 i, uint32 pid, uint256 h)
        external
        view
        returns (uint8 code, ExitIn memory x)
    {
        uint8 c = _exitCheck(mid, user, i, pid, h);
        code = c;
        if (c != 0) return (code, x);
        x = _exitIn(mkt[mid], opt[mid][i], pos[mid][user][i][pid], h);
    }
}

/// @dev Local minimal interface: the Outcome view weightView uses to read the winner; avoids importing the full
/// IOutcome.
interface IOutcomeResolution {
    function resolution(uint256 mid) external view returns (uint8 status, uint8 result, uint8 source, uint40 lockAt);
}
