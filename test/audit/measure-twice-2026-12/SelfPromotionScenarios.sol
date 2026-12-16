// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../../base/TestBase.sol";
import {Vm} from "../../base/Vm.sol";
import {IMarkets} from "../../../src/interfaces/IMarkets.sol";
import {ILensMarkets} from "../../../src/interfaces/ILens.sol";
import {IUnrigToken} from "../../../src/interfaces/IUnrigToken.sol";
import {Admin} from "../../../src/Admin.sol";
import {Settlement} from "../../../src/Settlement.sol";
import {Outcome} from "../../../src/Outcome.sol";
import {MarketFactory} from "../../../src/MarketFactory.sol";
import {
    PayIn,
    PayOut,
    ClaimItem,
    ItemResult,
    Receipt,
    PreviewBlock,
    ItemKind,
    ItemStatus,
    Status,
    Role,
    Mode,
    InputKind,
    MarketMeta,
    SettleRecord,
    ClaimInputs
} from "../../../src/interfaces/UnrigTypes.sol";
import {
    PositionInfo,
    PositionKey,
    PromoterOptionInfo,
    WeightInfo,
    OptionInfo,
    MarketInfo,
    SettlementRecordInfo,
    Entitlement,
    ReferralItem
} from "../../../src/interfaces/LensTypes.sol";

interface IErc20A {
    function balanceOf(address) external view returns (uint256);
    function mint(address, uint256) external;
    function approve(address, uint256) external returns (bool);
}

/// Scenario base for the self-promotion and creator-as-promoter tests.
///
/// One set of scenarios, run once on each layout:
///   · single-contract layout: `src/Markets.sol` (legacy pipeline, unsplit) + LensMarkets + the unsplit Lens;
///   · split layout as deployed: `MarketsSplit` deployed from the creation code in `out-ir-chk/` + LensMarkets.
/// Every expected value is computed in the test from the whitepaper formulas (protocol fee 15%; creator 40%, staking
/// pool 40%, Protocol Treasury 20%; the promoter gets 10% of the protocol fee and 2.5% of minting by promoter weight
/// ratio, taken out of the creator's share). Weights come from each position's own profitWeight and the frozenWeight
/// in Exit events, not from the promoter-side aggregates.
abstract contract SelfPromotionScenarios is TestBase {
    struct Env {
        IMarkets m;
        Admin admin;
        Settlement st;
        Outcome oc;
        MarketFactory fac;
        address stable;
        address conv;
        address unrig;
        address treasury;
        address team;
    }

    Env internal E;
    ILensMarkets[] internal lensList;
    /// Rolling hash of the BoughtIn / Exit events (topics + data), used as a fingerprint to compare layouts
    bytes32 internal evAcc;

    address internal constant aCRE = address(0xA11CE001);
    address internal constant aCRE2 = address(0xA11CE002);
    address internal constant aBOB = address(0xA11CE003);
    address internal constant aCAROL = address(0xA11CE004);
    address internal constant aDAVE = address(0xA11CE005);
    address internal constant aERIN = address(0xA11CE006);
    address internal constant aPROMO = address(0xA11CE007);
    address internal constant aPROMO2 = address(0xA11CE008);
    address internal constant aUNREG = address(0xA11CE009);

    uint256 internal constant aT0 = 1_700_000_000;
    uint256 internal constant aX = 1_000e18;
    uint40 internal constant aSTART = uint40(aT0);
    uint40 internal constant aEND = uint40(aT0 + 30 days);

    /// Promoter share = protocol fee / PROMO_FEE_DIV (10%) and minting / PROMO_MINT_DIV (2.5%)
    uint256 internal constant PROMO_FEE_DIV = 10;
    uint256 internal constant PROMO_MINT_DIV = 40;

    bytes32 internal constant T_BOUGHT =
        keccak256("BoughtIn(uint256,address,uint8,address,uint256,uint256,uint256,uint256)");
    bytes32 internal constant T_EXIT =
        keccak256("Exit(uint256,address,uint8,uint32,uint256,uint256,uint256,uint256,uint256)");
    bytes32 internal constant T_PAID = keccak256("Paid(uint256,address,uint8,address,uint256)");
    bytes32 internal constant T_ITEM = keccak256("ItemClaimed(uint256,address,uint8,uint256,uint256,uint8)");

    bytes4 internal constant SEL_NOTHING = bytes4(keccak256("NothingToClaim()"));
    bytes4 internal constant SEL_NOT_CLAIMABLE = bytes4(keccak256("ItemNotClaimable(uint256,uint256,uint8)"));

    function _commonSetup() internal {
        _fundU(aCRE);
        _fundU(aCRE2);
        _fundU(aBOB);
        _fundU(aCAROL);
        _fundU(aDAVE);
        _fundU(aERIN);
    }

    // ===== Helpers =====

    function _fundU(address who) internal {
        IErc20A(E.stable).mint(who, 1e40);
        vm.prank(who);
        IErc20A(E.stable).approve(E.conv, type(uint256).max);
    }

    function _bal(address tok, address who) internal view returns (uint256) {
        return IErc20A(tok).balanceOf(who);
    }

    function _reg(address who) internal returns (uint32 pid) {
        vm.prank(who);
        E.admin.registerPromoter();
        pid = E.admin.promoterId(who);
        assertTrue(pid != 0, "precondition: registered as promoter");
    }

    function _mkt(address creator, uint8 n) internal returns (uint256 mid) {
        return _mktAsset(creator, 0, n);
    }

    /// assetIdx: 0 = stablecoin-denominated, 1 = ETH-denominated
    function _mktAsset(address creator, uint8 assetIdx, uint8 n) internal returns (uint256 mid) {
        string[] memory labels = new string[](n);
        for (uint256 i = 0; i < n; ++i) {
            labels[i] = string.concat("Opt ", _u(i + 1));
        }
        vm.prank(creator);
        mid = E.fac
            .createMarket(
                assetIdx,
                aSTART,
                aEND,
                "audit market",
                "audit rules",
                labels,
                PayIn.STABLE,
                MarketMeta(bytes2(0), 0, 0, new bytes2[](0), new string[](0), "")
            );
    }

    /// Buys in and returns the promoter recorded in the BoughtIn event; also checks the event's mid / user / option /
    /// amount
    function _buy(address who, uint256 mid, uint8 opt, uint256 amt, address promoter)
        internal
        returns (address logged)
    {
        vm.recordLogs();
        vm.prank(who);
        E.m.buyIn(mid, opt, amt, promoter, PayIn.STABLE);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 hits;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter != address(E.m) || logs[i].topics[0] != T_BOUGHT) continue;
            assertEq(uint256(logs[i].topics[1]), mid, "BoughtIn.mid");
            assertEq(address(uint160(uint256(logs[i].topics[2]))), who, "BoughtIn.user");
            assertEq(uint256(logs[i].topics[3]), uint256(opt), "BoughtIn.option");
            uint256 a;
            (logged, a,,,) = abi.decode(logs[i].data, (address, uint256, uint256, uint256, uint256));
            assertEq(a, amt, "BoughtIn.amount");
            evAcc = keccak256(abi.encode(evAcc, logs[i].topics, logs[i].data));
            ++hits;
        }
        assertEq(hits, 1, "exactly one BoughtIn");
    }

    /// Buys in through the other two payment rails (USDC via Converter, native ETH); returns the promoter recorded in
    /// the event
    function _buyVia(address who, uint256 mid, uint8 opt, uint256 amt, address promoter, PayIn payIn)
        internal
        returns (address logged)
    {
        vm.recordLogs();
        vm.prank(who);
        E.m.buyIn{value: payIn == PayIn.ETH ? amt : 0}(mid, opt, amt, promoter, payIn);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 hits;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter != address(E.m) || logs[i].topics[0] != T_BOUGHT) continue;
            (logged,,,,) = abi.decode(logs[i].data, (address, uint256, uint256, uint256, uint256));
            ++hits;
        }
        assertEq(hits, 1, "exactly one BoughtIn");
    }

    /// Makes the price feed freshly updated (needed to reserve the minting quota on ETH-denominated markets)
    function _freshenFeed() internal virtual;

    /// Funds the account with USDC (6 decimals) and approves Converter
    function _fundUsdc(address who, uint256 amount6) internal virtual;

    /// Exits; returns the cash received and the frozenWeight from the Exit event
    function _exit(address who, uint256 mid, uint8 opt, uint32 pid, uint256 h)
        internal
        returns (uint256 cash, uint256 frozen)
    {
        uint256 b0 = _bal(E.stable, who);
        vm.recordLogs();
        vm.prank(who);
        E.m.exit(mid, opt, pid, h, 0, PayOut(false, false));
        cash = _bal(E.stable, who) - b0;
        uint256 net;
        (net, frozen) = _exitEvent(vm.getRecordedLogs());
        assertEq(net, cash, "Exit.net = cash received");
    }

    function _exitEvent(Vm.Log[] memory logs) private returns (uint256 net, uint256 frozen) {
        uint256 hits;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter != address(E.m) || logs[i].topics[0] != T_EXIT) continue;
            (,,, net, frozen,) = abi.decode(logs[i].data, (uint32, uint256, uint256, uint256, uint256, uint256));
            evAcc = keccak256(abi.encode(evAcc, logs[i].topics, logs[i].data));
            ++hits;
        }
        assertEq(hits, 1, "exactly one Exit");
    }

    function _report(uint256 mid, address creator, uint8 result) internal {
        if (block.timestamp < uint256(aEND) + 1 hours) vm.warp(uint256(aEND) + 1 hours);
        vm.prank(creator);
        E.oc.report(mid, result, PayIn.STABLE);
    }

    function _toLocked(uint256 mid) internal {
        vm.warp(uint256(aEND) + 14 hours);
        (uint8 st,,,) = E.oc.resolution(mid);
        assertEq(uint256(st), uint256(uint8(Status.LOCKED)), "precondition: locked");
    }

    function _finalizeAll(uint256 mid, uint8 n) internal {
        for (uint8 i = 0; i < n; ++i) {
            OptionInfo memory o = _optView(mid, i);
            if (o.used && !o.finalized) E.m.finalizeOption(mid, i);
        }
    }

    function _item(ItemKind k, uint256 mid, uint256 a, uint256 b) internal pure returns (ClaimItem[] memory items) {
        items = new ClaimItem[](1);
        items[0] = ClaimItem(uint8(k), mid, a, b);
    }

    function _po() internal pure returns (PayOut memory) {
        return PayOut(false, false);
    }

    // ===== Structured views =====
    // MarketsSplit has no structured views (positionView / optionView / marketView / weightView / promoterOption /
    // quoteExit exist only on the unsplit Markets), so everything is read through LensMarkets (lensList[0]); on the
    // single-contract layout the result is also compared field by field with Markets' own views.

    /// true on the single-contract layout, where Markets has its own structured views
    function _marketsHasViews() internal view virtual returns (bool);

    function _posView(uint256 mid, address user, uint8 i, uint32 pid) internal view returns (PositionInfo memory v) {
        PositionKey[] memory keys = new PositionKey[](1);
        keys[0] = PositionKey(i, pid);
        v = lensList[0].positionsByKeys(mid, user, keys)[0];
        if (_marketsHasViews()) {
            PositionInfo memory m = E.m.positionView(mid, user, i, pid);
            assertEq(
                keccak256(abi.encode(m.P, m.D, m.res, m.profitWeight, m.promoter)),
                keccak256(abi.encode(v.P, v.D, v.res, v.profitWeight, v.promoter)),
                "Markets.positionView = Lens.positionsByKeys"
            );
        }
    }

    function _optView(uint256 mid, uint8 i) internal view returns (OptionInfo memory v) {
        (OptionInfo[] memory items,) = lensList[0].optionsPage(mid, i, 1);
        v = items[0];
        if (_marketsHasViews()) {
            assertEq(
                keccak256(abi.encode(E.m.optionView(mid, i))),
                keccak256(abi.encode(v)),
                "Markets.optionView = Lens.optionsPage"
            );
        }
    }

    function _mktView(uint256 mid) internal view returns (MarketInfo memory v) {
        v = lensList[0].market(mid);
        if (_marketsHasViews()) {
            assertEq(
                keccak256(abi.encode(E.m.marketView(mid))), keccak256(abi.encode(v)), "Markets.marketView = Lens.market"
            );
        }
    }

    function _wView(uint256 mid) internal view returns (WeightInfo memory v) {
        v = lensList[0].weights(mid);
        if (_marketsHasViews()) {
            assertEq(
                keccak256(abi.encode(E.m.weightView(mid))),
                keccak256(abi.encode(v)),
                "Markets.weightView = Lens.weights"
            );
        }
    }

    function _promoOpt(uint256 mid, address promoter, uint8 i) internal view returns (PromoterOptionInfo memory v) {
        (PromoterOptionInfo[] memory items,) = lensList[0].promoterOptionsPage(mid, promoter, i, 1);
        v = items[0];
        if (_marketsHasViews()) {
            PromoterOptionInfo memory m = E.m.promoterOption(mid, promoter, i);
            assertEq(
                keccak256(abi.encode(m.pid, m.Wr, m.Sr, m.Er, m.weight)),
                keccak256(abi.encode(v.pid, v.Wr, v.Sr, v.Er, v.weight)),
                "Markets.promoterOption = Lens.promoterOptionsPage"
            );
        }
    }

    function _qExit(uint256 mid, address user, uint8 i, uint32 pid, uint256 h) internal view returns (uint256 code) {
        (uint8 c,,,) = lensList[0].quoteExit(mid, user, i, pid, h);
        code = c;
        if (_marketsHasViews()) {
            (uint8 mc,,,) = E.m.quoteExit(mid, user, i, pid, h);
            assertEq(uint256(mc), code, "Markets.quoteExit = Lens.quoteExit");
        }
    }

    // ===== Raw slots (computed here from the storage layout, not through MktSlots) =====

    function _sl(uint256 s) internal view returns (uint256) {
        return uint256(vm.load(address(E.m), bytes32(s)));
    }

    function _mktSlot(uint256 mid) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(mid, uint256(1))));
    }

    function _optSlot(uint256 mid, uint8 i) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(uint256(i), keccak256(abi.encode(mid, uint256(3))))));
    }

    function _posSlot(uint256 mid, address user, uint8 i, uint32 pid) internal pure returns (uint256) {
        bytes32 a = keccak256(abi.encode(mid, uint256(4)));
        bytes32 b = keccak256(abi.encode(user, a));
        bytes32 c = keccak256(abi.encode(uint256(i), b));
        return uint256(keccak256(abi.encode(uint256(pid), c)));
    }

    function _promoSlot(uint256 mid, uint8 i, uint32 pid) internal pure returns (uint256) {
        bytes32 a = keccak256(abi.encode(mid, uint256(5)));
        bytes32 b = keccak256(abi.encode(uint256(i), a));
        return uint256(keccak256(abi.encode(uint256(pid), b)));
    }

    function _umSlot(uint256 mid, address user) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(user, keccak256(abi.encode(mid, uint256(6))))));
    }

    /// Mkt slot 9, byte 27 = hasPromo
    function _hasPromoRaw(uint256 mid) internal view returns (bool) {
        return ((_sl(_mktSlot(mid) + 9) >> 216) & 0xff) != 0;
    }

    function _hasPromoView(uint256 mid) internal view returns (bool) {
        return E.m.claimInputs(mid, address(0), uint8(InputKind.CREATOR), 0, 0).hasPromo;
    }

    /// Every promoter-side aggregate on this market is 0: hasPromo, each option's Wp / Dp, the market's pprom / efrozP
    function _assertNoPromoAnywhere(uint256 mid, uint8 n) internal view {
        assertFalse(_hasPromoRaw(mid), "raw slot: hasPromo not set");
        assertFalse(_hasPromoView(mid), "claimInputs: hasPromo not set");
        uint256 ms = _mktSlot(mid);
        assertEq(_sl(ms + 6), 0, "Mkt.efrozP = 0");
        assertEq(_sl(ms + 8), 0, "Mkt.pprom = 0");
        for (uint8 i = 0; i < n; ++i) {
            uint256 os = _optSlot(mid, i);
            assertEq(_sl(os + 2) >> 128, 0, "Opt.Wp = 0");
            assertEq(_sl(os + 4), 0, "Opt.Dp = 0");
            OptionInfo memory o = _optView(mid, i);
            assertEq(o.Wp, 0, "optionView.Wp = 0");
            assertEq(o.promoWeightTotal, 0, "optionView.promoWeightTotal = 0");
        }
        assertEq(_wView(mid).promoNum, 0, "weights.promoNum = 0");
        for (uint256 k = 0; k < lensList.length; ++k) {
            assertEq(lensList[k].weights(mid).promoNum, 0, "Lens.weights.promoNum = 0");
            assertEq(lensList[k].market(mid).promoNum, 0, "Lens.market.promoNum = 0");
        }
    }

    /// The promoter has nothing recorded on this market: raw slots, Markets views, Lens and
    /// Settlement.referralItems are all 0
    function _assertNoPromoFor(uint256 mid, address promoter, uint8 n) internal view {
        uint32 pid = E.admin.promoterId(promoter);
        for (uint8 i = 0; i < n; ++i) {
            if (pid != 0) {
                uint256 ps = _promoSlot(mid, i, pid);
                assertEq(_sl(ps), 0, "Promo slot 0 (Wr) = 0");
                assertEq(_sl(ps + 1), 0, "Promo slot 1 (Sr) = 0");
                assertEq(_sl(ps + 2), 0, "Promo slot 2 (Er) = 0");
            }
            PromoterOptionInfo memory v = _promoOpt(mid, promoter, i);
            assertEq(v.Wr + v.Sr + v.Er + v.weight, 0, "promoter view all 0");
        }
        for (uint256 k = 0; k < lensList.length; ++k) {
            (PromoterOptionInfo[] memory items,) = lensList[k].promoterOptionsPage(mid, promoter, 0, uint256(n) + 1);
            for (uint256 j = 0; j < items.length; ++j) {
                assertEq(items[j].Wr + items[j].Sr + items[j].Er + items[j].weight, 0, "Lens promoter page all 0");
            }
        }
        (ReferralItem[] memory ri,) = E.st.referralItems(mid, promoter, 0, n);
        for (uint256 j = 0; j < ri.length; ++j) {
            assertEq(ri[j].fee + ri[j].unrig, 0, "referralItems all 0");
        }
    }

    // ===== Claims: preview ↔ Lens ↔ claim ↔ events ↔ balances =====

    struct CL {
        bytes32 hItems;
        bytes32 hReceipt;
        uint256 s0;
        uint256 u0;
        uint256 paidStable;
        uint256 paidUnrig;
        uint256 nItemEvents;
    }

    function _previewHash(address user, ClaimItem[] memory items) internal view returns (CL memory c) {
        (ItemResult[] memory pr, Receipt memory prc, PreviewBlock[] memory pb) = E.st.previewClaim(user, items, _po());
        assertEq(pb.length, 0, "preview has no blocking items");
        c.hItems = keccak256(abi.encode(pr));
        c.hReceipt = keccak256(abi.encode(prc));
        for (uint256 k = 0; k < lensList.length; ++k) {
            (ItemResult[] memory lr, Receipt memory lrc, PreviewBlock[] memory lb) =
                lensList[k].previewClaim(user, items, _po());
            assertEq(keccak256(abi.encode(lr)), c.hItems, "Lens preview items = Settlement preview");
            assertEq(keccak256(abi.encode(lrc)), c.hReceipt, "Lens preview receipt = Settlement preview");
            assertEq(lb.length, 0, "Lens preview has no blocking items");
        }
    }

    /// Previews (Settlement and every Lens), then claims; compares item results, receipt, Paid / ItemClaimed events
    /// and balance changes field by field
    function _claim(address user, ClaimItem[] memory items) internal returns (Receipt memory rc) {
        CL memory c = _previewHash(user, items);
        c.s0 = _bal(E.stable, user);
        c.u0 = _bal(E.unrig, user);
        vm.recordLogs();
        vm.prank(user);
        ItemResult[] memory res;
        (res, rc) = E.st.claim(items, _po());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(keccak256(abi.encode(res)), c.hItems, "claim items = preview items");
        assertEq(keccak256(abi.encode(rc)), c.hReceipt, "claim receipt = preview receipt");
        assertEq(_bal(E.stable, user) - c.s0, rc.stableTotal, "balance change = receipt stableTotal");
        assertEq(_bal(E.unrig, user) - c.u0, rc.unrigTotal, "balance change = receipt unrigTotal");
        _sumEvents(c, logs, user, res);
        assertEq(c.paidStable, rc.stableTotal, "Paid events total = receipt stableTotal");
        assertEq(c.paidUnrig, rc.unrigTotal, "Paid events total = receipt unrigTotal");
        assertEq(c.nItemEvents, items.length, "one ItemClaimed per item");
        uint256 sAmt;
        uint256 uAmt;
        for (uint256 i = 0; i < res.length; ++i) {
            sAmt += res[i].stableAmt;
            uAmt += res[i].unrigAmt;
        }
        assertEq(sAmt, rc.stableTotal, "sum of item stableAmt = receipt");
        assertEq(uAmt, rc.unrigTotal, "sum of item unrigAmt = receipt");
    }

    function _sumEvents(CL memory c, Vm.Log[] memory logs, address user, ItemResult[] memory res) internal view {
        for (uint256 i = 0; i < logs.length; ++i) {
            bytes32 t0 = logs[i].topics[0];
            if (logs[i].emitter == address(E.m) && t0 == T_PAID) {
                if (address(uint160(uint256(logs[i].topics[2]))) != user) continue;
                (, address tok, uint256 amount) = abi.decode(logs[i].data, (uint8, address, uint256));
                if (tok == E.stable) c.paidStable += amount;
                else if (tok == E.unrig) c.paidUnrig += amount;
            } else if (logs[i].emitter == address(E.st) && t0 == T_ITEM) {
                (,,, uint8 status) = abi.decode(logs[i].data, (uint8, uint256, uint256, uint8));
                assertEq(uint256(status), uint256(res[c.nItemEvents].status), "ItemClaimed.status = item result");
                ++c.nItemEvents;
            }
        }
    }

    function _claim1(address user, ItemKind k, uint256 mid, uint256 a, uint256 b) internal returns (Receipt memory) {
        return _claim(user, _item(k, mid, a, b));
    }

    function _status(address user, ItemKind k, uint256 mid, uint256 a, uint256 b) internal view returns (uint256) {
        (ItemResult[] memory pr,,) = E.st.previewClaim(user, _item(k, mid, a, b), _po());
        return pr[0].status;
    }

    /// The claim must revert with error selector sel
    function _claimReverts(address user, ClaimItem[] memory items, bytes4 sel, string memory why) internal {
        vm.prank(user);
        (bool ok, bytes memory ret) = address(E.st).call(abi.encodeCall(E.st.claim, (items, _po())));
        assertFalse(ok, why);
        bytes4 got;
        assembly {
            got := mload(add(ret, 0x20))
        }
        assertTrue(got == sel, string.concat(why, ": wrong error selector"));
    }

    /// If the preview says PAID, claims with the full checks; otherwise checks that the claim reverts with
    /// NothingToClaim and returns an empty receipt
    function _claimIfOwed(address user, ItemKind k, uint256 mid, uint256 a, uint256 b)
        internal
        returns (Receipt memory rc)
    {
        uint256 st = _status(user, k, mid, a, b);
        if (st == uint256(uint8(ItemStatus.PAID))) return _claim1(user, k, mid, a, b);
        assertEq(st, uint256(uint8(ItemStatus.NOTHING_OWED)), "if not PAID, must be NOTHING_OWED");
        _claimReverts(user, _item(k, mid, a, b), SEL_NOTHING, "nothing to claim: claim must revert");
    }

    // ===== Expected values (computed from the whitepaper) =====

    struct Exp {
        uint256 gross;
        uint256 fee;
        uint256 cF;
        uint256 Hf;
        uint256 stake;
        uint256 tre;
        uint256 D;
        uint256 rest; // remainder to the Protocol Treasury (zero winners, or zero winning-side weight)
        uint256 mint;
        uint256 uB;
        uint256 uC;
        uint256 Hu;
        uint256 mTre;
        uint256 mTeam;
    }

    function _feeSplit(Exp memory x) private pure {
        x.cF = (x.fee * 40) / 100;
        x.stake = (x.fee * 40) / 100;
        x.tre = (x.fee * 20) / 100;
        x.Hf = x.fee / PROMO_FEE_DIV; // promoter: 10% of the protocol fee
    }

    /// Normal settlement
    function _expOption(uint256 gross, uint256 wPrincipal, uint256 mint) internal pure returns (Exp memory x) {
        x.gross = gross;
        x.fee = ((gross - wPrincipal) * 15) / 100;
        _feeSplit(x);
        x.D = gross - wPrincipal - x.fee;
        x.mint = mint;
        x.uB = (mint * 70) / 100;
        x.uC = mint / 10;
        x.Hu = mint / PROMO_MINT_DIV; // promoter: 2.5% of minting
        x.mTre = (mint * 15) / 100;
        x.mTeam = mint / 20;
    }

    /// The winning side has principal but zero total weight: profit after the protocol fee goes to the Protocol
    /// Treasury, nothing is minted
    function _expGwZero(uint256 gross, uint256 wPrincipal) internal pure returns (Exp memory x) {
        x.gross = gross;
        x.fee = ((gross - wPrincipal) * 15) / 100;
        _feeSplit(x);
        x.rest = gross - wPrincipal - x.fee;
    }

    /// Zero winners: the protocol fee is taken on the whole pool, the rest goes to the Protocol Treasury, nothing is
    /// minted
    function _expZeroWinner(uint256 gross) internal pure returns (Exp memory x) {
        x.gross = gross;
        x.fee = (gross * 15) / 100;
        _feeSplit(x);
        x.rest = gross - x.fee;
    }

    function _ceilMul(uint256 a, uint256 num, uint256 den) internal pure returns (uint256) {
        return (a * num + den - 1) / den;
    }

    /// Settlement.record and every Lens's settlementRecord equal the expected values
    function _assertRecord(uint256 mid, Exp memory x, Mode mode, uint256 gw) internal view {
        (SettleRecord memory r,,) = E.st.record(mid);
        assertEq(uint256(r.mode), uint256(uint8(mode)), "record.mode");
        assertEq(r.cF, x.cF, "record.cF = fee x 40%");
        assertEq(r.Hf, x.Hf, "record.Hf = fee x 10%");
        assertEq(r.D, x.D, "record.D");
        assertEq(r.uB, x.uB, "record.uB = mint x 70%");
        assertEq(r.uC, x.uC, "record.uC = mint x 10%");
        assertEq(r.Hu, x.Hu, "record.Hu = mint x 2.5%");
        assertEq(r.Gw, gw, "record.Gw");
        for (uint256 k = 0; k < lensList.length; ++k) {
            SettlementRecordInfo memory s = lensList[k].settlementRecord(mid);
            assertEq(
                keccak256(abi.encode(s.mode, s.Hu, s.uB, s.Gw, s.uC, s.D, s.Hf, s.cF)),
                keccak256(abi.encode(r.mode, r.Hu, r.uB, r.Gw, r.uC, r.D, r.Hf, r.cF)),
                "Lens.settlementRecord = Settlement.record"
            );
        }
    }

    struct Flow {
        uint256 stake;
        uint256 treStable;
        uint256 treUnrig;
        uint256 teamUnrig;
        uint256 minted;
        uint256 vaultUnrig;
    }

    /// Settles explicitly and measures each party's balance change
    function _settle(uint256 mid) internal returns (Flow memory f) {
        address stk = E.m.STAKING();
        f.stake = _bal(E.stable, stk);
        f.treStable = _bal(E.stable, E.treasury);
        f.treUnrig = _bal(E.unrig, E.treasury);
        f.teamUnrig = _bal(E.unrig, E.team);
        f.minted = IUnrigToken(E.unrig).minted();
        f.vaultUnrig = _bal(E.unrig, address(E.m));
        E.st.settle(mid);
        f.stake = _bal(E.stable, stk) - f.stake;
        f.treStable = _bal(E.stable, E.treasury) - f.treStable;
        f.treUnrig = _bal(E.unrig, E.treasury) - f.treUnrig;
        f.teamUnrig = _bal(E.unrig, E.team) - f.teamUnrig;
        f.minted = IUnrigToken(E.unrig).minted() - f.minted;
        f.vaultUnrig = _bal(E.unrig, address(E.m)) - f.vaultUnrig;
    }

    function _assertFlow(Flow memory f, Exp memory x) internal pure {
        assertEq(f.stake, x.stake, "staking pool = 40% of protocol fee");
        assertEq(f.treStable, x.tre + x.rest, "Protocol Treasury = 20% of protocol fee + remainder");
        assertEq(f.treUnrig, x.mTre, "Protocol Treasury mint = 15%");
        assertEq(f.teamUnrig, x.mTeam, "Founding Team mint = 5%");
        assertEq(f.vaultUnrig, x.uB + x.uC, "minted into Markets = 70% + 10%");
        assertEq(f.minted, x.uB + x.uC + x.mTre + x.mTeam, "amount minted = sum of the shares");
    }

    function _w(uint256 mid, address user, uint8 opt, uint32 pid) internal view returns (uint256) {
        return _posView(mid, user, opt, pid).profitWeight;
    }

    /// Both sets of weight views (Markets and every Lens) equal the separately computed numerator and denominator
    function _assertWeights(uint256 mid, uint256 num, uint256 den) internal view {
        WeightInfo memory w = _wView(mid);
        assertEq(w.promoNum, num, "weightView.promoNum = total weight of positions with a promoter");
        assertEq(w.promoDen, den, "weightView.promoDen = total weight of all positions in the market");
        for (uint256 k = 0; k < lensList.length; ++k) {
            WeightInfo memory lw = lensList[k].weights(mid);
            assertEq(lw.promoNum, num, "Lens.weights.promoNum");
            assertEq(lw.promoDen, den, "Lens.weights.promoDen");
        }
    }
}
