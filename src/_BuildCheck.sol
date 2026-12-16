// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

// Build and size-check file: it imports every interface file and the libraries Windows, PayoutLib and
// FixedPointMathLib to confirm that
//   forge build --sizes
// produces a table, and gives the byte size of each of those three libraries (for FixedPointMathLib, only
// the functions src uses) inlined into an otherwise empty contract, as a baseline once the dispatch overhead
// is subtracted.
// Measurement only: it implements no contract, is not deployed, and no contract imports it.
//
// Section 1 also declares the abstract unsplit layouts, in which one contract implements several interfaces.

// ----- Section 1: interfaces, all imported; the unsplit layouts must compile -----
import "./interfaces/UnrigTypes.sol";
import "./interfaces/UnrigErrors.sol";
import "./interfaces/LensTypes.sol";
import {IUnrigToken} from "./interfaces/IUnrigToken.sol";
import {IAdmin} from "./interfaces/IAdmin.sol";
import {IMarkets} from "./interfaces/IMarkets.sol";
import {IMarketFactory} from "./interfaces/IMarketFactory.sol";
import {ISettlement, IClaims} from "./interfaces/ISettlement.sol";
import {IOutcome} from "./interfaces/IOutcome.sol";
import {IUmaAdapter} from "./interfaces/IUmaAdapter.sol";
import {ISovereignVoting} from "./interfaces/ISovereignVoting.sol";
import {IStaking, IStakeLedger} from "./interfaces/IStaking.sol";
import {IConverter, IConverterPsm} from "./interfaces/IConverter.sol";
import {IPriceOracle} from "./interfaces/IPriceOracle.sol";
import {ILensCore, ILensMarkets, ILensStake} from "./interfaces/ILens.sol";

// ----- Section 2: libraries -----
import {Windows} from "./lib/Windows.sol";
import {PayoutLib} from "./lib/PayoutLib.sol";
import {FixedPointMathLib} from "./lib/FixedPointMathLib.sol";

// FixedPointMathLib is an unmodified copy of Solady FixedPointMathLib v0.1.26
// (commit acd959aa4bd04720d640bf4e6a5c71037510cc4b).
// Solady has no `msb`; the `msb` wrapper below calls `log2`.

/// Unsplit: Settlement is also Claims
abstract contract _SettlementUnsplit is ISettlement, IClaims {
    function MARKETS() external view virtual override(ISettlement, IClaims) returns (address);
}

/// Unsplit: Staking is also StakeLedger; a constructor-parameter getter present in both is one function
abstract contract _StakingUnsplit is IStaking, IStakeLedger {
    function VOTING() external view virtual override(IStaking, IStakeLedger) returns (address);
    function TOKEN() external view virtual override(IStaking, IStakeLedger) returns (address);
    function ORIGIN() external view virtual override(IStaking, IStakeLedger) returns (uint256);
}

/// Unsplit: one Lens implements all three lens interfaces
abstract contract _LensUnsplit is ILensCore, ILensMarkets, ILensStake {}

/// Baseline: runtime bytes of an empty contract. Subtract it from the library `_BuildCheck*` contracts below to get the
/// net inlined bytes.
contract _BuildCheckEmpty {
    uint256 public v;

    function set(uint256 x) external {
        v = x;
    }
}

/// The only executable code on the interface side: the "is effective" inequality `minterEffective`
contract _BuildCheckEffective {
    function effective(uint40 t) external view returns (bool) {
        return minterEffective(t);
    }

    /// Puts the two source constants into bytecode to confirm they can be referenced
    function consts() external pure returns (uint256, uint256) {
        return (CREATE_FEE, BOND);
    }
}

/// Byte size with every Windows library function inlined once
contract _BuildCheckWindows {
    function commitOpen(uint256 n, uint256 e) external pure returns (bool) {
        return Windows.commitOpen(n, e);
    }

    function revealOpen(uint256 n, uint256 e) external pure returns (bool) {
        return Windows.revealOpen(n, e);
    }

    function finalAt(uint256 e) external pure returns (uint256) {
        return Windows.finalAt(e);
    }

    function govFailed(uint96 t, bool tie) external pure returns (bool) {
        return Windows.govFailed(t, tie);
    }

    function per(uint256 t, uint256 u0) external pure returns (uint256) {
        return Windows.per(t, u0);
    }

    function bnd(uint256 k, uint256 u0) external pure returns (uint256) {
        return Windows.bnd(k, u0);
    }

    function lockEnd(uint256 g, uint256 u0) external pure returns (uint256) {
        return Windows.lockEnd(g, u0);
    }

    function escrowWindow(uint256 n, uint256 r) external pure returns (bool) {
        return Windows.escrowWindow(n, r);
    }

    function lookback(uint256 n) external pure returns (uint256) {
        return Windows.lookback(n);
    }

    function checkPeriod(uint256 u0) external pure {
        Windows.checkPeriod(u0);
    }

    function relNum(uint256[6] calldata a) external pure returns (uint256) {
        return Windows.relNum(a[0], a[1], a[2], a[3], a[4], a[5]);
    }
}

/// Byte size with the PayoutLib functions `collect`, `pay` and `send` inlined once
contract _BuildCheckPayout {
    function collect(
        address conv,
        address stable,
        address ethlike,
        bool nativeWrap,
        address payer,
        uint256 amount,
        PayIn payIn,
        bool ethClass
    ) external payable {
        PayoutLib.collect(conv, stable, ethlike, nativeWrap, payer, amount, payIn, ethClass, msg.value);
    }

    function pay(address conv, address a0, address a1, address to, uint256 m0, uint256 m1, PayOut calldata out)
        external
        returns (uint256, uint256)
    {
        return PayoutLib.pay(conv, a0, a1, to, m0, m1, out);
    }

    function send(address token, address to, uint256 amount) external {
        PayoutLib.send(token, to, amount);
    }
}

/// Byte size with the FixedPointMathLib functions used in src inlined once (measurement only).
contract _BuildCheckMath {
    function expWad(int256 x) external pure returns (int256) {
        return FixedPointMathLib.expWad(x);
    }

    function lnWad(int256 x) external pure returns (int256) {
        return FixedPointMathLib.lnWad(x);
    }

    function msb(uint256 x) external pure returns (uint256) {
        return FixedPointMathLib.log2(x);
    }

    function mulDiv(uint256 a, uint256 b, uint256 d) external pure returns (uint256) {
        return FixedPointMathLib.mulDiv(a, b, d);
    }

    function mulDivUp(uint256 a, uint256 b, uint256 d) external pure returns (uint256) {
        return FixedPointMathLib.mulDivUp(a, b, d);
    }

    function fullMulDiv(uint256 a, uint256 b, uint256 d) external pure returns (uint256) {
        return FixedPointMathLib.fullMulDiv(a, b, d);
    }

    function fullMulDivUp(uint256 a, uint256 b, uint256 d) external pure returns (uint256) {
        return FixedPointMathLib.fullMulDivUp(a, b, d);
    }
}

/// Inlines three FixedPointMathLib functions on the Markets exit path:
/// `lnWad` (penalty), `mulDivUp` (penalty, both steps rounded up), `fullMulDiv` (exit bookkeeping Dn).
/// A tighter byte estimate for Markets than `_BuildCheckMath`; `expWad` is used only by PriceOracle.
contract _BuildCheckMathMarkets {
    function lnWad(int256 x) external pure returns (int256) {
        return FixedPointMathLib.lnWad(x);
    }

    function mulDivUp(uint256 a, uint256 b, uint256 d) external pure returns (uint256) {
        return FixedPointMathLib.mulDivUp(a, b, d);
    }

    function fullMulDiv(uint256 a, uint256 b, uint256 d) external pure returns (uint256) {
        return FixedPointMathLib.fullMulDiv(a, b, d);
    }
}

/// References every interface type once, to confirm ABI encoding/decoding is generated and no
/// declarations clash. Compile check only.
contract _BuildCheckTypes {
    function t1(Record calldata x) external pure returns (uint256) {
        return x.chunks.length + x.n;
    }

    function t2(Debit calldata d, ClaimItem calldata c, ItemResult calldata r, Receipt calldata rc)
        external
        pure
        returns (uint256)
    {
        return d.amount + c.mid + r.stableAmt + rc.stableTotal;
    }

    function t3(SettleOrder calldata s, SettleInputs calldata si, ClaimInputs calldata ci)
        external
        pure
        returns (uint256)
    {
        return s.stake + si.totalPrincipal + ci.posPrincipal + ci.posWeight + ci.netOwed;
    }

    /// The only cross-contract pricing types are the exit step's input and output; `exitInputs` returns `ExitIn` as is.
    function t4(ExitIn calldata e) external pure returns (uint256) {
        return e.W + e.M + e.h + e.pp + e.res;
    }

    function t5(ExitOut calldata e) external pure returns (uint256) {
        return e.penalty + e.net + e.keep + e.penR + e.released;
    }

    /// The fields used for the promoter weight ratio (`finalizedReady`, `promoDen` / `promoNum`)
    function t5b(SettleInputs calldata si, ClaimInputs calldata ci) external pure returns (uint256) {
        return (si.finalizedReady ? si.wWeight : 0) + (ci.finalizedReady ? ci.promoDen + ci.promoNum : 0)
            + ci.promoWeight + W_SCALE;
    }

    function t6(CommitItem[] calldata c, RevealItem[] calldata r) external pure returns (uint256) {
        return c.length + r.length;
    }

    function t7(PersonalRaw calldata p, KeyRaw calldata k, BallotRaw calldata b, GlobalRaw calldata g)
        external
        pure
        returns (uint256)
    {
        return uint256(p.stake) + k.c + b.amount + g.D;
    }

    function t8(AssetRaw calldata a, EntryRaw calldata e, BoostKey calldata bk, ClipOp calldata c)
        external
        pure
        returns (uint256)
    {
        return a.aCut + e.s1 + bk.W + uint256(uint32(c.g));
    }

    function t9(SettleRecord calldata s, PreviewBlock calldata p, Entry calldata en) external pure returns (uint256) {
        return s.Hu + p.itemIndex + uint256(uint160(en.a));
    }

    /// References every enum once (cross-contract structs carry them as uint8; this only confirms the enums can be
    /// referenced)
    function t10() external pure returns (uint8, uint8, uint8, uint8, uint8, uint8, uint8, uint8, uint8, uint8) {
        return (
            uint8(Status.GOV_FAILED),
            uint8(Source.VOTE),
            uint8(UmaState.IGNORED_LOCKED),
            uint8(Phase.GOV_FAILED),
            uint8(CommitGateCode.LOCKED),
            uint8(PayIn.ETH),
            uint8(Role.CREATE_FEE),
            uint8(Pool.UNRIG),
            uint8(Mode.GOV_FAIL),
            uint8(ItemKind.CREATOR_BOND)
        );
    }

    function t11() external pure returns (uint8, uint8, uint8, uint8, uint8, uint8, uint8, uint8, uint8) {
        return (
            uint8(ItemStatus.NOTHING_OWED),
            uint8(BlockReason.INVALID_ITEM),
            uint8(InputKind.REFERRAL),
            uint8(SourceStatus.OUT_OF_RANGE),
            uint8(QuoteCode.MARKET_ENDED),
            uint8(Rail.PROBE_UNAVAILABLE),
            uint8(BallotState.FREE),
            uint8(RecycleKind.CLIPPED_BOOST),
            uint8(RevealStatus.HASH_MISMATCH)
        );
    }

    function t12() external pure returns (uint8, bytes32, bytes32) {
        return (uint8(Utf8Field.OPTION_LABEL), NAME_MARKETS, NAME_LENS_STAKE);
    }

    /// References each interface type once, to confirm selector generation has no clashes.
    /// Without via-IR, a function returning 7 or more reference-type values hits Stack too deep
    /// (the legacy backend's 16-slot limit); Lens's multi-value views must keep within this.
    function iface(address a) external pure returns (IUnrigToken, IAdmin, IMarkets, IMarketFactory) {
        return (IUnrigToken(a), IAdmin(a), IMarkets(a), IMarketFactory(a));
    }

    function iface1b(address a) external pure returns (ISettlement, IClaims, IOutcome, IUmaAdapter) {
        return (ISettlement(a), IClaims(a), IOutcome(a), IUmaAdapter(a));
    }

    function iface2(address a)
        external
        pure
        returns (ISovereignVoting, IStaking, IStakeLedger, IConverter, IConverterPsm)
    {
        return (ISovereignVoting(a), IStaking(a), IStakeLedger(a), IConverter(a), IConverterPsm(a));
    }

    function iface3(address a) external pure returns (IPriceOracle, ILensCore, ILensMarkets, ILensStake) {
        return (IPriceOracle(a), ILensCore(a), ILensMarkets(a), ILensStake(a));
    }
}
