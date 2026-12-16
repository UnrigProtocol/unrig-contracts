// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {ILensCore, ILensMarkets, ILensStake} from "./interfaces/ILens.sol";
import "./interfaces/LensTypes.sol";
import {
    Entry,
    ClaimItem,
    PayOut,
    ItemResult,
    Receipt,
    PreviewBlock,
    SettleRecord,
    PersonalRaw,
    KeyRaw,
    BallotRaw,
    AssetRaw,
    minterEffective,
    NAME_TOKEN,
    NAME_ADMIN,
    NAME_MARKETS,
    NAME_FACTORY,
    NAME_SETTLEMENT,
    NAME_CLAIMS,
    NAME_OUTCOME,
    NAME_VOTING,
    NAME_STAKING,
    NAME_STAKE_LEDGER,
    NAME_ORACLE,
    NAME_CONVERTER,
    NAME_UMA_ADAPTER0,
    NAME_LENS,
    NAME_LENS_MARKETS,
    NAME_LENS_STAKE,
    NAME_EARLY_REWARDS,
    NAME_ECOSYSTEM_FUND
} from "./interfaces/UnrigTypes.sol";
import {IUnrigToken} from "./interfaces/IUnrigToken.sol";
import {IAdmin} from "./interfaces/IAdmin.sol";
import {IMarkets} from "./interfaces/IMarkets.sol";
import {ISettlement, IClaims} from "./interfaces/ISettlement.sol";
import {IOutcome} from "./interfaces/IOutcome.sol";
import {ISovereignVoting} from "./interfaces/ISovereignVoting.sol";
import {IStaking, IStakeLedger} from "./interfaces/IStaking.sol";
import {IPriceOracle} from "./interfaces/IPriceOracle.sol";
import {IConverter} from "./interfaces/IConverter.sol";
import {Windows} from "./lib/Windows.sol";
import "./interfaces/UnrigErrors.sol";

/// @title Lens
/// @notice Lens, unsplit layout: one contract serves the manifest names lens, lens.markets and lens.stake.
/// @dev `lensMarkets` / `lensStake` default to this address. It reads the structured views of the
/// unsplit `Markets`, which `MarketsSplit` does not have; the split layout uses split/LensCore,
/// split/LensMarkets and split/LensStake.
/// No storage, only immutables. Interface: interfaces/ILens.sol and interfaces/LensTypes.sol.
/// Paged views compute their bounds with `_bounds`, except `classifyPending` (its own loop over keys)
/// and `referralItems` (paged by Settlement). The `claimed` flags in `positionsByKeys` and
/// `promoterOptionsPage` are filled by Lens itself with a staticcall to Settlement.
/// @custom:security-contact security@unrig.io
contract Lens is ILensCore, ILensMarkets, ILensStake {
    // ----- Wiring, fixed at construction (public getters of the same name; not part of the ILens interface) -----
    address public immutable TOKEN;
    address public immutable ADMIN;
    address public immutable MARKETS;
    address public immutable FACTORY;
    address public immutable SETTLEMENT;
    address public immutable CLAIMS;
    address public immutable OUTCOME;
    address public immutable VOTING;
    address public immutable STAKING;
    address public immutable STAKE_LEDGER;
    address public immutable ORACLE;
    address public immutable CONVERTER;
    address public immutable UMA_ADAPTER0;
    address public immutable LENS_MARKETS;
    address public immutable LENS_STAKE;
    uint32 public immutable MINTER_INDEX;
    // M (m, the number of staking periods in 30 days) is `Windows.PERIODS`, the same library constant Staking uses.
    // ORIGIN (u0) is read from Staking at construction.
    uint256 internal constant M = Windows.PERIODS;

    uint256 public immutable ORIGIN;

    /// Constructor arguments packed into one struct; this affects only the creation code, not the runtime code.
    struct LensArgs {
        address token;
        address admin;
        address markets;
        address factory;
        address settlement;
        address claims;
        address outcome;
        address voting;
        address staking;
        address stakeLedger;
        address oracle;
        address converter;
        address umaAdapter0;
        address lensMarkets;
        address lensStake;
        uint32 minterIndex;
    }

    /// @dev Cross-checks the wiring (Markets.ADMIN, Claims.MARKETS, Staking.VOTING) and reverts without error
    /// data on a mismatch. A zero `lensMarkets` or `lensStake` means this address. ORIGIN is read from Staking.
    /// Emits no events.
    /// @param a The addresses of this version's contracts and the minter index (see LensArgs).
    constructor(LensArgs memory a) {
        // Cross-check the wiring at construction; a mismatch reverts without error data.
        if (IMarkets(a.markets).ADMIN() != a.admin) revert();
        if (IClaims(a.claims).MARKETS() != a.markets) revert();
        if (IStaking(a.staking).VOTING() != a.voting) revert();
        TOKEN = a.token;
        ADMIN = a.admin;
        MARKETS = a.markets;
        FACTORY = a.factory;
        SETTLEMENT = a.settlement;
        CLAIMS = a.claims;
        OUTCOME = a.outcome;
        VOTING = a.voting;
        STAKING = a.staking;
        STAKE_LEDGER = a.stakeLedger;
        ORACLE = a.oracle;
        CONVERTER = a.converter;
        UMA_ADAPTER0 = a.umaAdapter0;
        LENS_MARKETS = a.lensMarkets == address(0) ? address(this) : a.lensMarkets;
        LENS_STAKE = a.lensStake == address(0) ? address(this) : a.lensStake;
        MINTER_INDEX = a.minterIndex;
        ORIGIN = IStaking(a.staking).ORIGIN();
    }

    /// @dev Paging bounds. Views must not revert for any `count`, including type(uint256).max:
    /// `total - from` is computed only when from < total, and `from + count` only when count <= total - from.
    function _bounds(uint256 from, uint256 count, uint256 total) internal pure returns (uint256 end, uint256 next) {
        if (from >= total) return (from, 0);
        if (count == 0) return (from, from);
        end = count > total - from ? total : from + count;
        next = end < total ? end : 0;
    }

    // ----- LensCore (manifest name lens) -----

    /// @inheritdoc ILensCore
    function manifest() external view returns (uint32 minterIndex, Entry[] memory entries) {
        entries = new Entry[](18);
        entries[0] = Entry(NAME_TOKEN, TOKEN);
        entries[1] = Entry(NAME_ADMIN, ADMIN);
        entries[2] = Entry(NAME_MARKETS, MARKETS);
        entries[3] = Entry(NAME_FACTORY, FACTORY);
        entries[4] = Entry(NAME_SETTLEMENT, SETTLEMENT);
        entries[5] = Entry(NAME_CLAIMS, CLAIMS);
        entries[6] = Entry(NAME_OUTCOME, OUTCOME);
        entries[7] = Entry(NAME_VOTING, VOTING);
        entries[8] = Entry(NAME_STAKING, STAKING);
        entries[9] = Entry(NAME_STAKE_LEDGER, STAKE_LEDGER);
        entries[10] = Entry(NAME_ORACLE, ORACLE);
        entries[11] = Entry(NAME_CONVERTER, CONVERTER);
        entries[12] = Entry(NAME_UMA_ADAPTER0, UMA_ADAPTER0);
        entries[13] = Entry(NAME_LENS, address(this));
        entries[14] = Entry(NAME_LENS_MARKETS, LENS_MARKETS);
        entries[15] = Entry(NAME_LENS_STAKE, LENS_STAKE);
        entries[16] = Entry(NAME_EARLY_REWARDS, IUnrigToken(TOKEN).earlyRewards());
        entries[17] = Entry(NAME_ECOSYSTEM_FUND, IUnrigToken(TOKEN).ecosystemFund());
        minterIndex = MINTER_INDEX;
    }

    /// @inheritdoc ILensCore
    function versionStatus()
        external
        view
        returns (uint40 effectiveAt, bool effective, uint40 nextEffectiveAt, bool newMarketsStopped)
    {
        (,, effectiveAt,,) = IUnrigToken(TOKEN).minterStatus(MARKETS);
        effective = minterEffective(effectiveAt);
        (, nextEffectiveAt) = IUnrigToken(TOKEN).minterAt(uint256(MINTER_INDEX) + 1);
        newMarketsStopped = IAdmin(ADMIN).newMarketsStopped();
    }

    /// @inheritdoc ILensCore
    function adminInfo() external view returns (AdminInfo memory info) {
        IAdmin ad = IAdmin(ADMIN);
        info.owner = ad.owner();
        info.treasury = ad.treasury();
        info.team = ad.team();

        // The single UMA adapter fixed at deployment; `umaAdapter()` is its only getter.
        info.umaAdapter = ad.umaAdapter();
    }

    /// @inheritdoc ILensCore
    function tokenInfo() external view returns (TokenInfo memory info) {
        IUnrigToken tk = IUnrigToken(TOKEN);
        info.totalSupply = tk.totalSupply();
        info.minted = tk.minted();
        info.totalHeld = tk.totalHeld();
        info.available = tk.available();
        info.minterCount = tk.minterCount();
        info.heldByThisVersion = tk.heldOf(MARKETS);
        info.regDelay = tk.REG_DELAY();
    }

    /// @inheritdoc ILensCore
    function mintersPage(uint256 from, uint256 count) external view returns (MinterInfo[] memory items, uint256 next) {
        uint256 total = IUnrigToken(TOKEN).minterCount();
        uint256 end;
        (end, next) = _bounds(from, count, total);
        items = new MinterInfo[](end > from ? end - from : 0);
        for (uint256 i = from; i < end; ++i) {
            (address m, uint40 eff) = IUnrigToken(TOKEN).minterAt(i);
            items[i - from] = MinterInfo(i, m, eff, minterEffective(eff), IUnrigToken(TOKEN).heldOf(m));
        }
    }

    /// @inheritdoc ILensCore
    function promoterId(address p) external view returns (uint32) {
        return IAdmin(ADMIN).promoterId(p);
    }

    /// @inheritdoc ILensCore
    function marketStatusPage(uint256 fromMid, uint256 count)
        external
        view
        returns (MarketStatus[] memory items, uint256 next)
    {
        uint256 total = IMarkets(MARKETS).marketCount() + 1; // mid starts at 1; +1 for the half-open range
        uint256 from = fromMid < 1 ? 1 : fromMid;
        uint256 end;
        (end, next) = _bounds(from, count, total);
        items = new MarketStatus[](end > from ? end - from : 0);
        for (uint256 mid = from; mid < end; ++mid) {
            items[mid - from] = _marketStatus(mid);
        }
    }

    function _marketStatus(uint256 mid) internal view returns (MarketStatus memory s) {
        MarketInfo memory mv = IMarkets(MARKETS).marketView(mid);
        s.mid = mid;
        s.creator = mv.creator;
        s.asset = mv.asset;
        s.n = mv.n;
        s.startTime = mv.startTime;
        s.endTime = mv.endTime;
        s.createdAt = mv.createdAt;
        (s.status, s.result, s.source, s.lockAt) = IOutcome(OUTCOME).resolution(mid);
        (uint8 ph,, uint40 nextAt,,,,,) = IOutcome(OUTCOME).phase(mid);
        s.phase = ph;
        s.nextBoundaryAt = nextAt;
        (SettleRecord memory r, bool settled,) = ISettlement(SETTLEMENT).record(mid);
        s.settledMode = settled ? r.mode : 0;
    }

    /// @inheritdoc ILensCore
    function resolution(uint256 mid) external view returns (uint8 status, uint8 result, uint8 source, uint40 lockAt) {
        return IOutcome(OUTCOME).resolution(mid);
    }

    /// @inheritdoc ILensCore
    function phase(uint256 mid) external view returns (PhaseInfo memory p) {
        (
            uint8 ph,
            uint40 e,
            uint40 nextAt,
            uint8 option,
            bool hasReport,
            bool contested,
            bool creatorReported,
            uint40 deadlineAt
        ) = IOutcome(OUTCOME).phase(mid);
        p.phase = ph;
        p.nextBoundaryAt = nextAt;
        p.contested = contested;
        p.hasReport = hasReport;
        p.creatorReported = creatorReported;
        p.reportedOption = option;
        p.deadlineAt = deadlineAt;
        p.E = e;
    }

    /// @inheritdoc ILensCore
    function localReport(uint256 mid) external view returns (LocalInfo memory) {
        return IOutcome(OUTCOME).localView(mid);
    }

    /// @inheritdoc ILensCore
    function umaRequests(uint256 mid, uint256 fromOption, uint256 count)
        external
        view
        returns (UmaRequestInfo[] memory items, uint256 next)
    {
        (address creator,, uint8 n,) = IMarkets(MARKETS).brief(mid);
        if (creator == address(0)) return (new UmaRequestInfo[](0), 0);
        uint256 total = uint256(n) + 1; // options 0..n-1 and Void (index n)
        uint256 end;
        (end, next) = _bounds(fromOption, count, total);
        items = new UmaRequestInfo[](end > fromOption ? end - fromOption : 0);
        for (uint256 o = fromOption; o < end; ++o) {
            (address adapter, uint8 state, uint40 arrivalAt, bytes32 id) = IOutcome(OUTCOME).umaRequest(mid, uint8(o));
            items[o - fromOption] = UmaRequestInfo(uint8(o), adapter, state, arrivalAt, id);
        }
    }

    /// @inheritdoc ILensCore
    function protocolClause() external view returns (bytes memory) {
        return IOutcome(OUTCOME).PROTOCOL_CLAUSE();
    }

    // ----- LensMarkets (manifest name lens.markets) -----

    /// @inheritdoc ILensMarkets
    function market(uint256 mid) external view returns (MarketInfo memory) {
        return IMarkets(MARKETS).marketView(mid);
    }

    /// @inheritdoc ILensMarkets
    function optionsPage(uint256 mid, uint256 from, uint256 count)
        external
        view
        returns (OptionInfo[] memory items, uint256 next)
    {
        (address creator,, uint8 n,) = IMarkets(MARKETS).brief(mid);
        if (creator == address(0)) return (new OptionInfo[](0), 0);
        uint256 end;
        (end, next) = _bounds(from, count, n); // Void cannot be bought and has no option struct
        items = new OptionInfo[](end > from ? end - from : 0);
        for (uint256 i = from; i < end; ++i) {
            items[i - from] = IMarkets(MARKETS).optionView(mid, uint8(i));
        }
    }

    /// @inheritdoc ILensMarkets
    function positionsByKeys(uint256 mid, address user, PositionKey[] calldata keys)
        external
        view
        returns (PositionInfo[] memory items)
    {
        items = new PositionInfo[](keys.length);
        for (uint256 j; j < keys.length; ++j) {
            PositionInfo memory x = IMarkets(MARKETS).positionView(mid, user, keys[j].option, keys[j].pid);
            // Markets leaves `claimed` false; filled here
            x.claimed = IClaims(SETTLEMENT).positionClaimedOf(mid, user, keys[j].pid);
            items[j] = x;
        }
    }

    /// @inheritdoc ILensMarkets
    function weights(uint256 mid) external view returns (WeightInfo memory) {
        return IMarkets(MARKETS).weightView(mid);
    }

    /// @inheritdoc ILensMarkets
    function promoterOptionsPage(uint256 mid, address promoter, uint256 fromOption, uint256 count)
        external
        view
        returns (PromoterOptionInfo[] memory items, uint256 next)
    {
        (address creator,, uint8 n,) = IMarkets(MARKETS).brief(mid);
        if (creator == address(0)) return (new PromoterOptionInfo[](0), 0);
        uint256 end;
        (end, next) = _bounds(fromOption, count, uint256(n) + 1); // includes Void (index n)
        uint32 pid = IAdmin(ADMIN).promoterId(promoter);
        uint256 bits = IClaims(SETTLEMENT).referralClaimedOf(mid, pid); // read once, not inside the loop
        items = new PromoterOptionInfo[](end > fromOption ? end - fromOption : 0);
        for (uint256 i = fromOption; i < end; ++i) {
            PromoterOptionInfo memory x = IMarkets(MARKETS).promoterOption(mid, promoter, uint8(i));
            x.claimed = ((bits >> i) & 1) == 1;
            items[i - fromOption] = x;
        }
    }

    /// @inheritdoc ILensMarkets
    function userMarket(uint256 mid, address user) external view returns (uint256 netOwed) {
        return IMarkets(MARKETS).userMarketView(mid, user);
    }

    /// @inheritdoc ILensMarkets
    function bondPage(uint256 mid, address user, uint256 fromOption, uint256 count)
        external
        view
        returns (BondHead memory head, BondOptionInfo[] memory items, uint256 next)
    {
        (address creator,, uint8 n,) = IMarkets(MARKETS).brief(mid);
        if (creator == address(0)) return (head, new BondOptionInfo[](0), 0);
        head = IMarkets(MARKETS).bondHead(mid, user);
        uint256 end;
        (end, next) = _bounds(fromOption, count, uint256(n) + 1);
        items = new BondOptionInfo[](end > fromOption ? end - fromOption : 0);
        for (uint256 o = fromOption; o < end; ++o) {
            items[o - fromOption] = IMarkets(MARKETS).bondOption(mid, user, uint8(o));
        }
    }

    /// @inheritdoc ILensMarkets
    function textRef(uint256 mid) external view returns (bytes32 textHash, uint32 length, address[] memory chunks) {
        return IMarkets(MARKETS).textRef(mid);
    }

    /// @inheritdoc ILensMarkets
    function marketText(uint256 mid) external view returns (bytes memory) {
        return IMarkets(MARKETS).marketText(mid);
    }

    /// @inheritdoc ILensMarkets
    function quoteBuyIn(uint256 mid, uint8 i, uint256 amount)
        external
        view
        returns (uint8 code, uint256 snap, uint256 reserveRequested)
    {
        return IMarkets(MARKETS).quoteBuyIn(mid, i, amount);
    }

    /// @inheritdoc ILensMarkets
    function quoteExit(uint256 mid, address user, uint8 i, uint32 pid, uint256 h)
        external
        view
        returns (uint8 code, uint256 penalty, uint256 net, uint256 released)
    {
        return IMarkets(MARKETS).quoteExit(mid, user, i, pid, h);
    }

    /// @inheritdoc ILensMarkets
    function settlementRecord(uint256 mid) external view returns (SettlementRecordInfo memory out) {
        (SettleRecord memory r, bool settled,) = ISettlement(SETTLEMENT).record(mid);
        out.settled = settled;
        out.mode = r.mode;
        out.result = r.w;
        out.source = r.source;
        out.lockAt = r.lockAt;
        out.Hu = r.Hu;
        out.uB = r.uB;
        out.Gw = r.Gw;
        out.uC = r.uC;
        out.D = r.D;
        out.Hf = r.Hf;
        out.cF = r.cF;
    }

    /// @inheritdoc ILensMarkets
    function claimBreakdown(uint256 mid, address user) external view returns (Entitlement memory) {
        return IClaims(CLAIMS).entitlementOf(mid, user);
    }

    /// @inheritdoc ILensMarkets
    function referralItems(uint256 mid, address promoter, uint256 from, uint256 count)
        external
        view
        returns (ReferralItem[] memory items, uint256 next)
    {
        return IClaims(CLAIMS).referralItems(mid, promoter, from, count);
    }

    /// @inheritdoc ILensMarkets
    function previewClaim(address user, ClaimItem[] calldata items, PayOut calldata out)
        external
        view
        returns (ItemResult[] memory results, Receipt memory receipt, PreviewBlock[] memory blocks)
    {
        return IClaims(CLAIMS).previewClaim(user, items, out);
    }

    /// @inheritdoc ILensMarkets
    function usdcRails(address user, uint256 amount) external view returns (UsdcRails memory r) {
        r.inStatus = IConverter(CONVERTER).usdcInStatus(user, amount);
        r.outStatus = IConverter(CONVERTER).usdcOutStatus(user, amount);
        (r.usdcOut, r.stableDust) = IConverter(CONVERTER).quoteUsdcOut(amount);
    }

    /// @inheritdoc ILensMarkets
    function ethPrice(uint256 amount) external view returns (OracleInfo memory o) {
        o.usd = IPriceOracle(ORACLE).ethUsdValue(amount);
        (o.uniStatus, o.clStatus, o.uniPrice, o.clPrice) = IPriceOracle(ORACLE).sourceStatus();
    }

    // ----- LensStake (manifest name lens.stake) -----

    /// @inheritdoc ILensStake
    function stakingParams() external view returns (StakingParams memory p) {
        p.staking = STAKING;
        p.stakeLedger = STAKE_LEDGER;
        p.voting = VOTING;
        p.token = IStaking(STAKING).TOKEN();
        p.asset0 = IStakeLedger(STAKE_LEDGER).ASSET(0);
        p.asset1 = IStakeLedger(STAKE_LEDGER).ASSET(1);
        p.converter = IStakeLedger(STAKE_LEDGER).CONVERTER();
        p.origin = ORIGIN;
        p.minterIndex = IStaking(STAKING).MINTER_INDEX();
    }

    /// @inheritdoc ILensStake
    function stakeOf(address user) external view returns (uint256) {
        return IStaking(STAKING).stakeOf(user);
    }

    /// @inheritdoc ILensStake
    function previewClaimReward(address user, uint32 maxClassify)
        external
        returns (uint256 amount0, uint256 amount1, bool more, bool held)
    {
        bytes memory p = _callPreview(
            STAKING, abi.encodeCall(IStaking.previewClaim, (user, maxClassify)), PreviewClaim.selector
        );
        return abi.decode(p, (uint256, uint256, bool, bool));
    }

    /// @inheritdoc ILensStake
    function previewUnstake(address user, uint32 maxClassify) external returns (UnstakePreview memory u) {
        bytes memory p = _callPreview(
            STAKING, abi.encodeCall(IStaking.previewUnstake, (user, maxClassify)), PreviewUnstake.selector
        );
        (u.stake, u.free, u.lockedUpper, u.occupied, u.locked, u.more, u.held) =
            abi.decode(p, (uint256, uint256, uint256, uint256, uint256, bool, bool));
    }

    /// @inheritdoc ILensStake
    function previewQuota(address voter, uint256 mid, uint32 maxClassify) external returns (QuotaPreview memory q) {
        (,,, uint40 startTime) = IMarkets(MARKETS).brief(mid);
        bytes memory p = _callPreview(
            STAKING, abi.encodeCall(IStaking.previewQuota, (voter, mid, startTime, maxClassify)), PreviewQuota.selector
        );
        (q.q, q.hist, q.stake, q.used, q.prev, q.more, q.held) =
            abi.decode(p, (uint256, uint256, uint256, uint256, uint256, bool, bool));
    }

    /// @inheritdoc ILensStake
    function previewBoost(address user) external returns (BoostPreview memory b) {
        bytes memory p = _callPreview(STAKING, abi.encodeCall(IStaking.previewBoost, (user)), PreviewBoost.selector);
        (b.keys, b.held, b.stopAt, b.totalWeight, b.poolOwed0, b.poolOwed1) =
            abi.decode(p, (BoostKey[], bool, uint40, uint256, uint256, uint256));
    }

    /// @dev CALL only: the wrapped preview writes storage before reverting with its result, so under STATICCALL
    /// it would fail instead.
    function _callPreview(address target, bytes memory data, bytes4 sel) internal returns (bytes memory payload) {
        (bool ok, bytes memory ret) = target.call(data);
        if (ok) revert PreviewNotReverted();
        if (ret.length >= 4 && bytes4(ret) == sel) {
            assembly {
                payload := add(ret, 4)
                mstore(payload, sub(mload(ret), 4))
            }
            return payload;
        }
        assembly {
            revert(add(ret, 0x20), mload(ret))
        }
    }

    /// @inheritdoc ILensStake
    function keysOf(address user, uint256 from, uint256 count)
        external
        view
        returns (KeyInfo[] memory items, uint256 next)
    {
        uint256 total = IStaking(STAKING).personalRaw(user).keyTail;
        uint256 end;
        (end, next) = _bounds(from, count, total);
        items = new KeyInfo[](end > from ? end - from : 0);
        for (uint256 j = from; j < end; ++j) {
            KeyRaw memory r = IStaking(STAKING).keyAt(user, uint32(j));
            items[j - from] = KeyInfo(r.g, r.c, r.W, r.X, r.ready, uint40(Windows.lockEnd(r.g, ORIGIN)));
        }
    }

    /// @inheritdoc ILensStake
    function ballotState(address user, uint256 mid) external view returns (BallotInfo memory b) {
        BallotRaw memory r = IStaking(STAKING).ballotRaw(user, mid);
        uint256 g = Windows.per(r.R, ORIGIN);
        b.amount = r.amount;
        b.state = r.state;
        b.R = r.R;
        b.boostStart = uint40(Windows.bnd(g + 1, ORIGIN));
        b.boostEnd = uint40(Windows.bnd(g + 1 + M, ORIGIN));
        b.lockEnd = uint40(Windows.lockEnd(g, ORIGIN));
    }

    /// @inheritdoc ILensStake
    function classifyPending(address user, uint256 fromKey, uint256 maxKeys)
        external
        view
        returns (uint256 count, uint256 nextKey)
    {
        PersonalRaw memory p = IStaking(STAKING).personalRaw(user);
        uint40 nowTs = uint40(block.timestamp);
        uint256 j = fromKey > p.unreadyHead ? fromKey : p.unreadyHead;
        uint256 scanned;
        for (; j < p.keyTail; ++j) {
            if (scanned >= maxKeys) return (count, j);
            ++scanned;
            KeyRaw memory r = IStaking(STAKING).keyAt(user, uint32(j));
            if (Windows.bnd(r.g, ORIGIN) > nowTs || r.minPendingR > nowTs) continue;
            for (uint32 i = r.nDone; i < r.nBallots; ++i) {
                uint256 bmid = IStaking(STAKING).bucketAt(user, r.g, i);
                if (IStaking(STAKING).ballotRaw(user, bmid).R <= nowTs) ++count;
            }
        }
        return (count, 0);
    }

    /// @inheritdoc ILensStake
    function releaseState() external view returns (ReleaseInfo memory info) {
        info.a0 = _asset(0);
        info.a1 = _asset(1);
    }

    function _asset(uint256 i) internal view returns (AssetRelease memory x) {
        AssetRaw memory a = IStakeLedger(STAKE_LEDGER).assetRaw(i);
        x.asset = IStakeLedger(STAKE_LEDGER).ASSET(i);
        x.aCut = a.aCut;
        x.carry = a.carry;
        x.relCut = a.relCut;
        x.injected = a.injected;
        x.paidOut = a.paidOut;
        x.nInj = a.nInj;
        x.nRec = a.nRec;
        x.injIAct = a.injIAct;
        x.injIFull = a.injIFull;
        x.recIAct = a.recIAct;
        x.recIFull = a.recIFull;
    }

    /// @inheritdoc ILensStake
    function pendingBoundaries() external view returns (uint256) {
        return IStakeLedger(STAKE_LEDGER).pendingBoundaries();
    }

    /// @inheritdoc ILensStake
    function votingCase(uint256 mid) external view returns (VotingCaseInfo memory c) {
        (c.E, c.n, c.startTime, c.opened, c.g) = ISovereignVoting(VOTING).caseOf(mid);
        (uint96 topVotes, bool tie, uint8 leader, uint96 committed, uint96 revealed) =
            ISovereignVoting(VOTING).tallyOf(mid);
        c.topVotes = topVotes;
        c.tie = tie;
        c.leader = leader;
        c.committed = committed;
        c.revealed = revealed;
        (c.failed, c.winner) = ISovereignVoting(VOTING).verdictOf(mid);
    }

    /// @inheritdoc ILensStake
    function votingBallot(uint256 mid, address voter) external view returns (VotingBallotInfo memory b) {
        (uint96 amount, bool revealed, uint8 option) = ISovereignVoting(VOTING).ballotOf(mid, voter);
        b.amount = amount;
        b.revealed = revealed;
        b.option = option;
        b.commitHash = ISovereignVoting(VOTING).commitHashOf(mid, voter);
    }

    /// @inheritdoc ILensStake
    function votingVotesPage(uint256 mid, uint256 fromOption, uint256 count)
        external
        view
        returns (OptionVotes[] memory items, uint256 next)
    {
        (address creator,, uint8 n,) = IMarkets(MARKETS).brief(mid);
        uint256 total = creator == address(0) ? 0 : uint256(n) + 1;
        uint256 end;
        (end, next) = _bounds(fromOption, count, total);
        items = new OptionVotes[](end > fromOption ? end - fromOption : 0);
        for (uint256 o = fromOption; o < end; ++o) {
            items[o - fromOption] = OptionVotes(uint8(o), ISovereignVoting(VOTING).votesOf(mid, uint8(o)));
        }
    }
}
