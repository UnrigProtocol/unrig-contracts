// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, VotingStub, ConverterStub, MarketsStub} from "../mocks/SettlementStubs.sol";
import {Settlement} from "../../src/Settlement.sol";
import {Outcome} from "../../src/Outcome.sol";
import {PayOut, ClaimItem, SettleInputs, ClaimInputs} from "../../src/interfaces/UnrigTypes.sol";
import {Windows} from "../../src/lib/Windows.sol";

/// Gas on the Settlement critical paths (minimum gasLimit found by bisection, plus actual usage).
/// Callees: the real Outcome (the result predicate really runs: brief / clock / uAt / tallyOf are all cold calls),
/// plus Markets / Admin / SovereignVoting / Converter stubs.
/// What the stubs leave out: applySettlement only writes the order (nine slots) and payClaims only records and
/// returns a Receipt, so the real Markets' transfers to protocol addresses, releaseAndMint, inject and _pay
/// (including the USDC rail) are not counted. settleInputs / claimInputs read from a storage struct (cold slot count
/// on the same order as the real Markets).
contract SettlementGasTest is TestBase {
    AdminStub admin;
    VotingStub voting;
    ConverterStub conv;
    MarketsStub markets;
    Outcome outcome;
    Settlement s;

    uint256 constant T0 = 1_700_000_000;
    uint40 END;

    function setUp() public {
        vm.warp(T0);
        admin = new AdminStub();
        voting = new VotingStub();
        conv = new ConverterStub();
        markets = new MarketsStub();
        outcome = new Outcome(address(markets), address(admin), address(voting));
        s = new Settlement(address(markets), address(outcome), address(admin), address(conv));
        END = uint40(T0 + 1 days);
        for (uint256 m = 1; m <= 2; ++m) {
            markets.setBrief(m, address(0xC0), END, 3, uint40(T0));
            markets.setSettleInputs(m, _inputs());
            _setClaimInputs(m);
            voting.setTally(m, 10, false, 1);
        }
        admin.setPromoter(address(this), 7);
        vm.warp(END + Windows.B168); // markets 1 and 2 locked by governance
    }

    function _inputs() internal pure returns (SettleInputs memory i) {
        i.n = 3;
        i.totalPrincipal = 3000e18;
        i.penaltyPool = 100e18;
        i.reserved = 31000e18;
        i.bondEntries = 3;
        i.bondSharesW = 2;
        i.wPrincipal = 1000e18;
        i.wWeight = 5e36;
        i.wBucket = 10000e18;
        i.finalizedReady = true;
    }

    function _setClaimInputs(uint256 m) internal {
        ClaimInputs memory c;
        c.creator = address(this); // this test contract is also the creator (minGasLimit calls from this contract)
        c.n = 3;
        c.posPrincipal = 400e18;
        c.posWeight = 2e36;
        markets.setClaimInputs(m, 0, c); // POSITION_WIN
        ClaimInputs memory b;
        b.creator = address(this);
        b.n = 3;
        b.bondEntries = 3;
        b.bondSharesKey = 2;
        b.userBondShares = 1;
        b.userBondTotal = 1;
        b.creatorBondBound = true;
        b.creatorBondOption = 1;
        markets.setClaimInputs(m, 2, b); // BOND
        ClaimInputs memory cr;
        cr.creator = address(this);
        cr.n = 3;
        cr.hasPromo = true;
        cr.finalizedReady = true;
        cr.promoDen = 8e36;
        cr.promoNum = 3e36;
        markets.setClaimInputs(m, 3, cr); // CREATOR
        ClaimInputs memory r;
        r.n = 3;
        r.finalizedReady = true;
        r.promoDen = 8e36;
        r.promoWeight = 1e36;
        markets.setClaimInputs(m, 4, r); // REFERRAL
    }

    function _one(uint8 kind, uint256 mid, uint256 a) internal pure returns (ClaimItem[] memory items) {
        items = new ClaimItem[](1);
        items[0] = ClaimItem(kind, mid, a, 0);
    }

    function _out() internal pure returns (PayOut memory) {
        return PayOut(false, false);
    }

    function _measureClaim(string memory name, ClaimItem[] memory items) internal {
        bytes memory data = abi.encodeCall(Settlement.claim, (items, _out()));
        uint256 lim = minGasLimit(address(s), data, 21_000, 3_000_000);
        uint256 g = gasBefore();
        s.claim(items, _out());
        uint256 used = gasAfter(g);
        assertUnderCap(lim, name);
        reportGas(name, used, lim);
    }

    // ═════ settle ═════

    function test_gas_settle_option() public {
        bytes memory data = abi.encodeCall(Settlement.settle, (1));
        uint256 lim = minGasLimit(address(s), data, 21_000, 3_000_000);
        uint256 g = gasBefore();
        s.settle(1);
        uint256 used = gasAfter(g);
        assertUnderCap(lim, "settle OPTION");
        reportGas("settle OPTION (gov-locked, real Outcome)", used, lim);
    }

    // ═════ claim ═════

    function test_gas_claim_first_buy_in_lazy_settle() public {
        _measureClaim("claim BUY first (lazy settle + item, direct)", _one(0, 2, 0));
    }

    function test_gas_claim_later_buy_in() public {
        s.settle(1);
        _measureClaim("claim BUY later (settled market, direct)", _one(0, 1, 0));
    }

    function test_gas_claim_bond() public {
        s.settle(1);
        _measureClaim("claim BOND (creator share + own share)", _one(1, 1, 0));
    }

    function test_gas_claim_creator_fee() public {
        s.settle(1);
        _measureClaim("claim CREATOR_FEE (hasPromo, ready)", _one(2, 1, 0));
    }

    function test_gas_claim_referral_1_and_2() public {
        s.settle(1);
        _measureClaim("claim REFERRAL x1", _one(3, 1, 0));
        ClaimItem[] memory two = new ClaimItem[](2);
        two[0] = ClaimItem(3, 1, 1, 0);
        two[1] = ClaimItem(3, 1, 2, 0);
        _measureClaim("claim REFERRAL x2 (same market, merged debits)", two);
    }

    function test_gas_claim_batch_buy_in_ref_ref() public {
        ClaimItem[] memory items = new ClaimItem[](3);
        items[0] = ClaimItem(0, 1, 0, 0);
        items[1] = ClaimItem(3, 1, 0, 0);
        items[2] = ClaimItem(3, 1, 1, 0);
        uint256 g = gasBefore();
        s.previewClaim(address(this), items, _out());
        uint256 pv = gasAfter(g);
        log("[gas] previewClaim [BUY, REF, REF] unsettled market used=", pv);
        _measureClaim("claim [BUY, REF, REF] first (lazy settle)", items);
    }

    // ═════ Views ═════

    function test_gas_views() public {
        uint256 g = gasBefore();
        s.record(1);
        log("[gas] record unsettled-locked (computes) used=", gasAfter(g));
        g = gasBefore();
        s.entitlementOf(1, address(this));
        log("[gas] entitlementOf unsettled-locked used=", gasAfter(g));
        s.settle(1);
        g = gasBefore();
        s.record(1);
        log("[gas] record settled used=", gasAfter(g));
        g = gasBefore();
        s.entitlementOf(1, address(this));
        log("[gas] entitlementOf settled used=", gasAfter(g));
        g = gasBefore();
        s.referralItems(1, address(this), 0, 3);
        log("[gas] referralItems 3 items used=", gasAfter(g));
    }
}
