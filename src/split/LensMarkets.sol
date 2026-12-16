// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {ILensMarkets} from "../interfaces/ILens.sol";
import "../interfaces/LensTypes.sol";
import {ClaimItem, PayOut, ItemResult, Receipt, PreviewBlock, SettleRecord} from "../interfaces/UnrigTypes.sol";
import {IAdmin} from "../interfaces/IAdmin.sol";
import {IMarkets} from "../interfaces/IMarkets.sol";
import {ISettlement, IClaims} from "../interfaces/ISettlement.sol";
import {IPriceOracle} from "../interfaces/IPriceOracle.sol";
import {IConverter} from "../interfaces/IConverter.sol";
import {MktSlots} from "../lib/MktSlots.sol";
import {ExitMath} from "../lib/ExitMath.sol";
import {MarketAcc} from "../lib/MarketAcc.sol";
import {ExitIn, ExitOut} from "../interfaces/UnrigTypes.sol";

/// @dev Local minimal interface: `MarketsSplit` exposes raw storage reads instead of structured views; this contract
/// decodes them. `extsload` and `exitInputs` are not in `IMarkets`; both `MarketsSplit` and `Markets` implement them.
interface IMarketsRaw {
    function extsload(bytes32[] calldata slots) external view returns (bytes32[] memory);
    function exitInputs(uint256 mid, address user, uint8 i, uint32 pid, uint256 h)
        external
        view
        returns (uint8 code, ExitIn memory x);
    function STABLE() external view returns (address);
    function ETHLIKE() external view returns (address);
}

/// @dev Local minimal interface: the Outcome resolution view.
interface IOutcomeResolution {
    function resolution(uint256 mid) external view returns (uint8 status, uint8 result, uint8 source, uint40 lockAt);
}

/// @title LensMarkets
/// @notice Split layout: LensMarkets (manifest name lens.markets).
/// @dev Function set = ILensMarkets, the same as in the unsplit Lens.
/// @custom:security-contact security@unrig.io
contract LensMarkets is ILensMarkets {
    // ----- Wiring, fixed at construction (public getters of the same name; not part of the ILens interface) -----
    address public immutable ADMIN;
    address public immutable MARKETS;
    address public immutable SETTLEMENT;
    address public immutable CLAIMS;
    address public immutable OUTCOME;
    address public immutable CONVERTER;
    address public immutable ORACLE;

    /// Used by `market` to map `assetIdx` to the asset address. Both are immutables of `MarketsSplit`,
    /// read from `markets_` once at construction.
    address public immutable STABLE;
    address public immutable ETHLIKE;

    /// @dev Cross-checks the wiring (Markets.ADMIN, Claims.MARKETS) and reverts without error data on a
    /// mismatch; reads STABLE and ETHLIKE from Markets. Emits no events.
    /// @param admin_ This version's Admin.
    /// @param markets_ This version's Markets (MarketsSplit, or an unsplit Markets).
    /// @param settlement_ This version's Settlement.
    /// @param claims_ This version's claims contract.
    /// @param outcome_ This version's Outcome.
    /// @param converter_ This version's Converter.
    /// @param oracle_ This version's price oracle.
    constructor(
        address admin_,
        address markets_,
        address settlement_,
        address claims_,
        address outcome_,
        address converter_,
        address oracle_
    ) {
        if (IMarkets(markets_).ADMIN() != admin_) revert();
        if (IClaims(claims_).MARKETS() != markets_) revert();
        ADMIN = admin_;
        MARKETS = markets_;
        SETTLEMENT = settlement_;
        CLAIMS = claims_;
        OUTCOME = outcome_;
        CONVERTER = converter_;
        ORACLE = oracle_;
        STABLE = IMarketsRaw(markets_).STABLE();
        ETHLIKE = IMarketsRaw(markets_).ETHLIKE();
    }

    /// @dev Reads `n` consecutive slots from `base` in one batched `extsload` call, not one call per slot.
    function _run(uint256 base, uint256 n) private view returns (bytes32[] memory) {
        bytes32[] memory q = new bytes32[](n);
        for (uint256 i; i < n; ++i) {
            q[i] = bytes32(base + i);
        }
        return IMarketsRaw(MARKETS).extsload(q);
    }

    /// @dev Reads two non-adjacent slots in one call.
    function _two(uint256 a, uint256 b2) private view returns (bytes32, bytes32) {
        bytes32[] memory q = new bytes32[](2);
        q[0] = bytes32(a);
        q[1] = bytes32(b2);
        bytes32[] memory r = IMarketsRaw(MARKETS).extsload(q);
        return (r[0], r[1]);
    }

    /// @dev Reads one slot.
    function _one(uint256 a) private view returns (bytes32) {
        bytes32[] memory q = new bytes32[](1);
        q[0] = bytes32(a);
        return IMarketsRaw(MARKETS).extsload(q)[0];
    }

    /// @dev Market accumulator G at t = min(now, endTime), plus t and M.
    /// Inputs: endTime (Mkt slot 0), M (slot 3), G and tG (slot 4).
    function _gNow(uint256 mid) private view returns (uint256 g, uint40 t, uint256 m) {
        bytes32[] memory w = _run(MktSlots.mkt(mid), 5);
        t = MarketAcc.clamp(uint40(MktSlots.u(w[0], 27, 40)));
        m = MktSlots.u(w[3], 0, 128);
        g = MarketAcc.gAt(MktSlots.u(w[4], 0, 160), uint40(MktSlots.u(w[4], 20, 40)), m, t);
    }

    /// @dev `T` of option i now (advanced to `min(now, endTime)`).
    function _tNow(uint256 mid, uint8 i) private view returns (uint256) {
        (uint256 g, uint40 t,) = _gNow(mid);
        bytes32[] memory o = _run(MktSlots.opt(mid, i), 3);
        return MarketAcc.tAt(
            MktSlots.u(o[0], 0, 160),
            uint40(MktSlots.u(o[0], 20, 40)),
            MktSlots.u(o[1], 0, 160),
            MktSlots.u(o[2], 0, 128),
            g,
            t
        );
    }

    /// @dev `Opt`, 5 slots (0: T|tI|fin|used; 1: GI|bucket; 2: W|Wp; 3: D; 4: Dp)
    function _optionView(uint256 mid, uint8 i) private view returns (OptionInfo memory v) {
        (uint256 g, uint40 tt,) = _gNow(mid);
        bytes32[] memory o = _run(MktSlots.opt(mid, i), 5);
        v.option = i;
        v.W = MktSlots.u(o[2], 0, 128);
        v.Wp = MktSlots.u(o[2], 16, 128);
        v.D = MktSlots.u(o[3], 0, 256);
        v.Dp = MktSlots.u(o[4], 0, 256);
        v.bucket = MktSlots.u(o[1], 20, 96);
        v.used = MktSlots.b(o[0], 26);
        v.finalized = MktSlots.b(o[0], 25);
        v.T = MarketAcc.tAt(
            MktSlots.u(o[0], 0, 160), uint40(MktSlots.u(o[0], 20, 40)), MktSlots.u(o[1], 0, 160), v.W, g, tt
        );
        v.tI = tt;
        v.GI = g;
        v.profitWeightTotal = v.W * v.T - v.D;
        v.promoWeightTotal = v.Wp * v.T - v.Dp;
    }

    /// @dev `Pos`, 2 slots (0: P|res|rsv0; 1: D)
    function _positionView(uint256 mid, address user, uint8 i, uint32 pid)
        private
        view
        returns (PositionInfo memory v)
    {
        bytes32[] memory q = _run(MktSlots.pos(mid, user, i, pid), 2);
        v.option = i;
        v.pid = pid;
        v.promoter = pid == 0 ? address(0) : IAdmin(ADMIN).promoterAt(pid);
        v.P = MktSlots.u(q[0], 0, 128);
        v.res = MktSlots.u(q[0], 16, 96);
        v.D = MktSlots.u(q[1], 0, 256);
        v.claimed = false; // filled by the caller
        uint256 raw = v.P * _tNow(mid, i);
        v.profitWeight = raw > v.D ? raw - v.D : 0;
    }

    /// @dev `Promo`, 3 slots (0: Wr|rsv0; 1: Sr; 2: Er)
    function _promoterOption(uint256 mid, address promoter_, uint8 i)
        private
        view
        returns (PromoterOptionInfo memory v)
    {
        uint32 pid = IAdmin(ADMIN).promoterId(promoter_);
        v.option = i;
        v.pid = pid;
        v.promoter = promoter_;
        v.claimed = false; // filled by the caller
        if (pid == 0) return v;
        bytes32[] memory p = _run(MktSlots.promo(mid, i, pid), 3);
        v.Wr = MktSlots.u(p[0], 0, 128);
        v.Sr = MktSlots.u(p[1], 0, 256);
        v.Er = MktSlots.u(p[2], 0, 168);
        uint256 raw = v.Wr * _tNow(mid, i);
        v.weight = (raw > v.Sr ? raw - v.Sr : 0) + v.Er;
    }

    function _bounds(uint256 from, uint256 count, uint256 total) internal pure returns (uint256 end, uint256 next) {
        if (from >= total) return (from, 0);
        if (count == 0) return (from, from);
        end = count > total - from ? total : from + count;
        next = end < total ? end : 0;
    }

    /// @inheritdoc ILensMarkets
    function market(uint256 mid) external view returns (MarketInfo memory) {
        MarketInfo memory v;
        bytes32[] memory w = _run(MktSlots.mkt(mid), 12);
        v.mid = mid;
        v.creator = MktSlots.addr(w[0], 0);
        v.assetIdx = uint8(MktSlots.u(w[0], 20, 8));
        v.asset = v.assetIdx == 0 ? STABLE : ETHLIKE;
        v.n = uint8(MktSlots.u(w[0], 21, 8));
        v.startTime = uint40(MktSlots.u(w[0], 22, 40));
        v.endTime = uint40(MktSlots.u(w[0], 27, 40));
        v.textHash = w[1];
        v.textLength = uint32(MktSlots.u(w[2], 0, 32));
        v.chunkCount = uint8(MktSlots.u(w[2], 4, 8));
        v.createdAt = uint40(MktSlots.u(w[2], 5, 40));
        v.bondEntries = MktSlots.u(w[2], 10, 64);
        v.usedCount = uint8(MktSlots.u(w[2], 18, 8));
        v.finalizedCount = uint8(MktSlots.u(w[2], 19, 8));
        v.finalizedReady = v.finalizedCount == v.usedCount;
        v.totalPrincipal = MktSlots.u(w[3], 0, 128);
        v.penaltyPool = MktSlots.u(w[3], 16, 128);
        v.efroz = MktSlots.u(w[5], 0, 168);
        v.efrozP = MktSlots.u(w[6], 0, 168);
        v.promoDen = MktSlots.u(w[7], 0, 168) + v.efroz;
        v.promoNum = MktSlots.u(w[8], 0, 168) + v.efrozP;
        v.reserved = MktSlots.u(w[9], 0, 96);
        v.penaltyReserved = MktSlots.u(w[9], 12, 96);
        v.creatorBondBound = MktSlots.b(w[9], 24);
        v.creatorBondOption = uint8(MktSlots.u(w[9], 25, 8));
        v.applied = MktSlots.b(w[9], 26);
        v.optionPoolPaid = MktSlots.u(w[10], 0, 128);
        v.bondPaid = MktSlots.u(w[10], 16, 128);
        v.unrigIn = MktSlots.u(w[11], 0, 96);
        v.unrigPaid = MktSlots.u(w[11], 12, 96);
        v.M = v.totalPrincipal;
        v.tG = MarketAcc.clamp(v.endTime);
        v.G = MarketAcc.gAt(MktSlots.u(w[4], 0, 160), uint40(MktSlots.u(w[4], 20, 40)), v.M, v.tG);
        return v;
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
        (end, next) = _bounds(from, count, n);
        items = new OptionInfo[](end > from ? end - from : 0);
        for (uint256 i = from; i < end; ++i) {
            items[i - from] = _optionView(mid, uint8(i));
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
            PositionInfo memory x = _positionView(mid, user, keys[j].option, keys[j].pid);
            x.claimed = IClaims(SETTLEMENT).positionClaimedOf(mid, user, keys[j].pid);
            items[j] = x;
        }
    }

    /// @inheritdoc ILensMarkets
    function weights(uint256 mid) external view returns (WeightInfo memory) {
        WeightInfo memory v;
        bytes32[] memory w = _run(MktSlots.mkt(mid), 10);
        v.n = uint8(MktSlots.u(w[0], 21, 8));
        v.settled = MktSlots.b(w[9], 26);
        v.usedCount = uint8(MktSlots.u(w[2], 18, 8));
        v.finalizedCount = uint8(MktSlots.u(w[2], 19, 8));
        v.finalizedReady = v.finalizedCount == v.usedCount;
        v.promoDen = MktSlots.u(w[7], 0, 168) + MktSlots.u(w[5], 0, 168); // dTotal + efroz
        v.promoNum = MktSlots.u(w[8], 0, 168) + MktSlots.u(w[6], 0, 168); // pprom + efrozP
        // Only Outcome knows the winner; Markets holds no result state (same as Markets.weightView)
        (uint8 status, uint8 result,,) = IOutcomeResolution(OUTCOME).resolution(mid);
        v.winner = status == 3 ? result : v.n;
        if (status == 3 && result < v.n) {
            bytes32[] memory o = _run(MktSlots.opt(mid, result), 4);
            v.winnerWeight = MktSlots.u(o[2], 0, 128) * _tNow(mid, result) - MktSlots.u(o[3], 0, 256);
        }
        return v;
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
        (end, next) = _bounds(fromOption, count, uint256(n) + 1);
        uint32 pid = IAdmin(ADMIN).promoterId(promoter);
        uint256 bits = IClaims(SETTLEMENT).referralClaimedOf(mid, pid);
        items = new PromoterOptionInfo[](end > fromOption ? end - fromOption : 0);
        for (uint256 i = fromOption; i < end; ++i) {
            PromoterOptionInfo memory x = _promoterOption(mid, promoter, uint8(i));
            x.claimed = ((bits >> i) & 1) == 1;
            items[i - fromOption] = x;
        }
    }

    /// @inheritdoc ILensMarkets
    /// @custom:impl `um[mid][user]` (slot 6). The value is a `uint128` alone in its slot, so the high 128 bits
    /// are zero.
    /// It is still masked explicitly, so that if the slot is ever shared with another field this line
    /// does not silently read the neighbor's bits.
    function userMarket(uint256 mid, address user) external view returns (uint256 netOwed) {
        return MktSlots.u(_one(MktSlots.um(mid, user)), 0, 128);
    }

    /// @inheritdoc ILensMarkets
    function bondPage(uint256 mid, address user, uint256 fromOption, uint256 count)
        external
        view
        returns (BondHead memory head, BondOptionInfo[] memory items, uint256 next)
    {
        (address creator,, uint8 n,) = IMarkets(MARKETS).brief(mid);
        if (creator == address(0)) return (head, new BondOptionInfo[](0), 0);
        {
            // `Mkt` slot 2: bondEntries (offset 10, uint64); slot 9: the two creator bond fields
            (bytes32 w2, bytes32 w9) = _two(MktSlots.mkt(mid) + 2, MktSlots.mkt(mid) + 9);
            head.bondEntries = MktSlots.u(w2, 10, 64);
            head.userBondTotal = MktSlots.u(_one(MktSlots.userBondTotal(mid, user)), 0, 64);
            head.creatorBondBound = MktSlots.b(w9, 24);
            head.creatorBondOption = uint8(MktSlots.u(w9, 25, 8));
        }
        uint256 end;
        (end, next) = _bounds(fromOption, count, uint256(n) + 1);
        items = new BondOptionInfo[](end > fromOption ? end - fromOption : 0);
        for (uint256 o = fromOption; o < end; ++o) {
            (bytes32 bs, bytes32 ubs) =
                _two(MktSlots.bondShares(mid, uint8(o)), MktSlots.userBondShares(mid, user, uint8(o)));
            items[o - fromOption] = BondOptionInfo({
                option: uint8(o), bondShares: MktSlots.u(bs, 0, 64), userBondShares: MktSlots.u(ubs, 0, 64)
            });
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
        // `MarketsSplit.exitInputs` returns the assembled exit input and the quote is priced here.
        // No slot decoding: exit pricing is the shared `ExitMath.exitStep`.
        // The sentinel is `x.h == 0`: if `_exitCheck` fails, `x` is all zero; if it passes, `h > 0`
        // (`h == 0` fails as ZERO_AMOUNT). The result equals `Markets.quoteExit`.
        // See the comment above `MarketsSplit.exitInputs`.
        (uint8 c, ExitIn memory x) = IMarketsRaw(MARKETS).exitInputs(mid, user, i, pid, h);
        if (x.h == 0) return (c, 0, 0, 0);
        // Calls the internal `ExitMath` library rather than `MarketMath` by address: the split layout
        // puts pricing in a separate contract, while the unsplit `Markets` inlines it and has no `MATH`.
        // The library works with both layouts and is the same source both execution paths use.
        ExitOut memory r = ExitMath.exitStep(x);
        return (c, r.penalty, r.net, r.released);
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
}
