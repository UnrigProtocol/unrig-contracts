// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {ILensCore, ILensMarkets} from "../interfaces/ILens.sol";
import "../interfaces/LensTypes.sol";
import {
    Entry,
    SettleRecord,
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
} from "../interfaces/UnrigTypes.sol";
import {IUnrigToken} from "../interfaces/IUnrigToken.sol";
import {IAdmin} from "../interfaces/IAdmin.sol";
import {IMarkets} from "../interfaces/IMarkets.sol";
import {ISettlement} from "../interfaces/ISettlement.sol";
import {IOutcome} from "../interfaces/IOutcome.sol";

/// @title LensCore
/// @notice Split layout: LensCore (manifest name lens).
/// @dev In the split layout each of the three manifest names (lens, lens.markets, lens.stake) is its own
/// contract. Function set = ILensCore, the same as in the unsplit Lens.
/// @custom:security-contact security@unrig.io
contract LensCore is ILensCore {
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

    struct CoreArgs {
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

    /// @dev Cross-checks the wiring (Markets.ADMIN) and reverts without error data on a mismatch.
    /// Emits no events.
    /// @param a The addresses of this version's contracts and the minter index (see CoreArgs).
    constructor(CoreArgs memory a) {
        if (IMarkets(a.markets).ADMIN() != a.admin) revert();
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
        LENS_MARKETS = a.lensMarkets;
        LENS_STAKE = a.lensStake;
        MINTER_INDEX = a.minterIndex;
    }

    function _bounds(uint256 from, uint256 count, uint256 total) internal pure returns (uint256 end, uint256 next) {
        if (from >= total) return (from, 0);
        if (count == 0) return (from, from);
        end = count > total - from ? total : from + count;
        next = end < total ? end : 0;
    }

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
        uint256 total = IMarkets(MARKETS).marketCount() + 1;
        uint256 from = fromMid < 1 ? 1 : fromMid;
        uint256 end;
        (end, next) = _bounds(from, count, total);
        items = new MarketStatus[](end > from ? end - from : 0);
        for (uint256 mid = from; mid < end; ++mid) {
            items[mid - from] = _marketStatus(mid);
        }
    }

    function _marketStatus(uint256 mid) internal view returns (MarketStatus memory s) {
        // Reads the market through `lens.markets`, not `Markets.marketView`: `MarketsSplit` has no
        // `marketView` (its structured views are decoded in LensMarkets), so a direct call would always
        // revert in the split layout. The storage slots are not decoded here either, so there is only one
        // decoder. Market views belong to `lens.markets`; LensCore only pages status.
        // `LENS_MARKETS` is fixed at construction and may be LensMarkets or an unsplit Lens; both implement `market`.
        MarketInfo memory mv = ILensMarkets(LENS_MARKETS).market(mid);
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
        uint256 end;
        (end, next) = _bounds(fromOption, count, uint256(n) + 1);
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
}
