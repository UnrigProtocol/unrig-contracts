// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, VotingStub, ConverterStub, MarketsStub, SettlementHarness} from "../mocks/SettlementStubs.sol";
import {Outcome} from "../../src/Outcome.sol";
import {
    PayOut,
    ClaimItem,
    ItemResult,
    Receipt,
    PreviewBlock,
    SettleInputs,
    ClaimInputs,
    SettleRecord
} from "../../src/interfaces/UnrigTypes.sol";
import {Entitlement, ReferralItem} from "../../src/interfaces/LensTypes.sol";
import {Windows} from "../../src/lib/Windows.sol";
import {
    AlreadySettled,
    NotSettleable,
    MarketNotFound,
    InvalidClaimItem,
    ItemNotClaimable,
    NothingToClaim
} from "../../src/interfaces/UnrigErrors.sol";

/// Behavior checks for Settlement, run against a real Outcome and four stubs.
contract SettlementTest is TestBase {
    AdminStub admin;
    VotingStub voting;
    ConverterStub conv;
    MarketsStub markets;
    Outcome outcome;
    SettlementHarness s;

    address constant CREATOR = address(0xC0);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant MID = 1;
    uint40 END;

    function setUp() public {
        vm.warp(T0);
        admin = new AdminStub();
        voting = new VotingStub();
        conv = new ConverterStub();
        markets = new MarketsStub();
        outcome = new Outcome(address(markets), address(admin), address(voting));
        s = new SettlementHarness(address(markets), address(outcome), address(admin), address(conv));
        END = uint40(T0 + 1 days);
        markets.setBrief(MID, CREATOR, END, 3, uint40(T0));
        markets.setBrief(2, CREATOR, END, 3, uint40(T0));
    }

    // ───── Fixtures ─────
    function _inputs(uint256 wWeight, uint256 bondSharesW) internal pure returns (SettleInputs memory i) {
        i.n = 3;
        i.totalPrincipal = 3000e18;
        i.penaltyPool = 100e18;
        i.reserved = 31000e18;
        i.bondEntries = 1;
        i.bondSharesW = bondSharesW;
        i.wPrincipal = 1000e18;
        i.wWeight = wWeight;
        i.wBucket = 10000e18;
        i.finalizedReady = true;
    }

    function _lockGov(uint256 mid, uint8 leader) internal {
        vm.warp(END + Windows.B168);
        voting.setTally(mid, 10, false, leader);
    }

    function _positionItem(uint256 mid, uint256 b) internal pure returns (ClaimItem memory) {
        return ClaimItem(0, mid, 0, b);
    }

    function _out() internal pure returns (PayOut memory) {
        return PayOut(false, false);
    }

    function _setPositionWin() internal {
        ClaimInputs memory c;
        c.creator = CREATOR;
        c.n = 3;
        c.posPrincipal = 400e18;
        c.posWeight = 2e36;
        markets.setClaimInputs(MID, 0, c);
    }

    function _settledOption() internal {
        markets.setSettleInputs(MID, _inputs(5e36, 0));
        _lockGov(MID, 1);
        s.settle(MID);
    }

    // ═════ settle ═════

    /// Expected values worked out by hand from the whitepaper (not derived from the implementation).
    /// WP Ch.2: total fund pool 3000 + 100 = 3100, winning principal 1000, profit pool 2100; protocol fee 15% = 315,
    /// distributable profit 1785; fee split: creator 40% = 126 (the promoter's 10% = 31.5 comes out of it),
    /// staking pool 40% = 126, Protocol Treasury 20% = 63, Founding Team 0.
    /// WP Ch.6, "Distribution": minted = reserved 31000 − winning bucket 10000 = 21000: traders 70% = 14700,
    /// creator 10% = 2100 (promoter 2.5% = 525), Protocol Treasury 15% = 3150, Founding Team 5% = 1050.
    function test_settle_option_record_and_order() public {
        _settledOption();
        (SettleRecord memory r, bool settled, uint8 st) = s.record(MID);
        assertTrue(settled, "settled");
        assertEq(uint256(st), 3, "status LOCKED");
        assertEq(uint256(r.mode), 1, "mode OPTION");
        assertEq(uint256(r.w), 1, "w");
        assertEq(uint256(r.source), 3, "source GOV");
        assertEq(uint256(r.lockAt), END + Windows.B168, "lockAt = R");
        assertEq(r.Gw, 5e36, "Gw");
        assertEq(r.D, 1785e18, "D = 2100 - 315");
        assertEq(r.cF, 126e18, "cF 40% of 315");
        assertEq(r.Hf, 31.5e18, "Hf 10% of 315");
        assertEq(r.uB, 14700e18, "uB 70% of 21000");
        assertEq(r.uC, 2100e18, "uC 10% of 21000");
        assertEq(r.Hu, 525e18, "Hu 2.5% of 21000");
        (uint256 stake, uint256 tre, uint256 zwr, uint256 mv, uint256 mt, uint256 mtm, uint256 b2t, uint256 cb2t) =
            markets.lastOrder(MID);
        assertEq(stake, 126e18, "stake 40%");
        assertEq(tre, 63e18, "treasury 20%");
        assertEq(stake + tre + r.cF, 315e18, "the three shares add up to the protocol fee; the team gets none");
        assertEq(zwr, 0, "no rest");
        assertEq(mv, 16800e18, "mintVault uB+uC");
        assertEq(mt, 3150e18, "mintTreasury 15%");
        assertEq(mtm, 1050e18, "mintTeam 5%");
        assertEq(mv + mt + mtm, 21000e18, "the four parts add up to the amount minted");
        assertEq(b2t, 100e18, "bond pool to treasury (no one on w): 1 x 100");
        assertEq(cb2t, 0, "creator bond");
        vm.expectRevert(abi.encodeWithSelector(AlreadySettled.selector, MID));
        s.settle(MID);
    }

    /// The winning side has principal but never carried any risk (`wWeight == 0`): settled like zero winners.
    ///
    /// What separates this from zero winners (WP Ch.4, "5. Special Cases") is whether anyone holds a position in the
    /// winning option; the only difference left between the two branches is the base of the protocol fee:
    ///   · zero winners = nobody holds the winning option ⟹ `_computeZeroWinner`, fee on the total fund pool,
    ///     `mint = 0`, the reservation released in full;
    ///   · this branch = someone does hold it, but was the only money in the whole market every second from entry to
    ///     expiry (`1 − p == 0`; the clamp to zero in `MarketAcc.tAt` freezes `T` for the whole span) ⟹ the winners
    ///     get their principal back first (WP Ch.2), the protocol fee is charged on the profit pool and split as usual,
    ///     distributable profit `D` goes to the Protocol Treasury, and no $UNRIG is minted at all (WP Ch.4,
    ///     "5. Special Cases"; WP Ch.6; the traders' 70% goes only to winners, by allocation weight:
    ///     WP Ch.6, "Distribution").
    ///
    /// The key assertions:
    ///   (1) `r.mode == OPTION`: the fee on the profit pool and principal-first repayment rely on not taking
    ///       `ZERO_WINNER`; if `if (In.wWeight == 0)` is wired to `_computeZeroWinner`, the `mode` assertion points
    ///       straight at the cause.
    ///   (2) the fee split and the promoter's 10% (`cF`, `Hf`) equal those of the `wWeight > 0` test: split as usual;
    ///   (3) `uB`, `uC`, `Hu` and all three mint legs are 0: not a single $UNRIG is minted, and Markets releases the
    ///       whole reservation.
    ///
    /// The positive control is `test_settle_option_record_and_order` (same file, `_inputs(5e36, 0)`): it asserts
    /// `uC == 2100e18`, `Hu == 525e18`, `mv == 16800e18` (= uB + uC), `mt == 3150e18`, `mtm == 1050e18`, i.e. minting
    /// goes ahead when `wWeight > 0`. Only together do the two tests show that this one catches "weight is zero", not
    /// "nothing is ever minted".
    function test_settle_gw_zero_subbranch() public {
        markets.setSettleInputs(MID, _inputs(0, 1));
        _lockGov(MID, 1);
        s.settle(MID);
        (SettleRecord memory r,,) = s.record(MID);
        // (1) normal-settlement fee basis, not ZERO_WINNER (the zero-winner branch has mode 2)
        assertEq(uint256(r.mode), 1, "mode is still OPTION: fee on the profit pool, winners' principal repaid first");
        assertEq(r.D, 0, "D stored 0");
        // (2) fee as usual: creator 40% and promoter 10% equal those of the wWeight > 0 test
        assertEq(r.cF, 126e18, "cF as usual");
        assertEq(r.Hf, 31.5e18, "Hf as usual (the promoter's 10%)");
        // (3) not a single $UNRIG is minted
        assertEq(r.uB, 0, "uB stored 0");
        assertEq(r.uC, 0, "uC is 0 (no $UNRIG for the creator)");
        assertEq(r.Hu, 0, "Hu is 0 (no $UNRIG for the promoter)");
        (uint256 stake, uint256 tre, uint256 zwr, uint256 mv, uint256 mt, uint256 mtm, uint256 b2t,) =
            markets.lastOrder(MID);
        assertEq(stake, 126e18, "staking pool 40% as usual");
        assertEq(tre, 63e18, "treasury 20% as usual");
        assertEq(zwr, 1785e18, "D to treasury");
        assertEq(mv + mt + mtm, 0, "all three mint legs are 0: the whole reservation is released");
        assertEq(b2t, 0, "someone on w");
    }

    function test_settle_void_govfail() public {
        markets.setSettleInputs(MID, _inputs(5e36, 0));
        _lockGov(MID, 3); // n = 3 → Void
        s.settle(MID);
        (SettleRecord memory r,,) = s.record(MID);
        assertEq(uint256(r.mode), 3, "VOID");
        (uint256 stake,,,,,, uint256 b2t,) = markets.lastOrder(MID);
        assertEq(stake, 0, "no fee");
        assertEq(b2t, 100e18, "no one on Void -> pool to treasury");

        markets.setSettleInputs(2, _inputs(5e36, 0));
        voting.setTally(2, 0, false, 0); // zero votes → governance failure
        s.settle(2);
        (r,,) = s.record(2);
        assertEq(uint256(r.mode), 4, "GOV_FAIL");
        (,,,,,,, uint256 cb2t) = markets.lastOrder(2);
        assertEq(cb2t, 100e18, "creator bond forfeited (100)");
    }

    function test_settle_not_settleable_and_not_found() public {
        vm.expectRevert(abi.encodeWithSelector(NotSettleable.selector, MID));
        s.settle(MID);
        vm.expectRevert(abi.encodeWithSelector(MarketNotFound.selector, uint256(9)));
        s.settle(9);
    }

    // ═════ claim ═════

    function test_claim_position_lazy_settle_then_already_claimed() public {
        markets.setSettleInputs(MID, _inputs(5e36, 0));
        _lockGov(MID, 1);
        _setPositionWin();
        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = _positionItem(MID, 0);
        (ItemResult[] memory res, Receipt memory rc) = s.claim(items, _out());
        assertTrue(markets.applied(MID), "lazy settle applied");
        assertEq(uint256(res[0].status), 0, "PAID");
        assertEq(res[0].stableAmt, 1114e18, "principal 400 + profit 1785 * 2/5 = 714");
        assertEq(res[0].unrigAmt, 5880e18, "unrig 14700 * 2/5");
        assertEq(rc.stableTotal, 1114e18, "receipt stable");
        assertEq(rc.unrigTotal, 5880e18, "receipt unrig");
        assertEq(markets.lastPayee(), address(this), "pays msg.sender");
        assertEq(uint256(s.claimedOf(MID, address(this))), 1, "bit 1");
        (ItemResult[] memory pr,,) = s.previewClaim(address(this), items, _out());
        assertEq(uint256(pr[0].status), 1, "ALREADY_CLAIMED in preview");
        vm.expectRevert(NothingToClaim.selector);
        s.claim(items, _out());
    }

    function test_claim_referral_not_ready_then_paid_and_paging() public {
        _settledOption();
        admin.setPromoter(address(this), 7);
        ClaimInputs memory c;
        c.n = 3;
        c.promoDen = 8e36;
        c.promoWeight = 1e36;
        markets.setClaimInputs(MID, 4, c); // finalizedReady = false
        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(3, MID, 2, 0);
        vm.expectRevert(abi.encodeWithSelector(ItemNotClaimable.selector, uint256(0), MID, uint8(3)));
        s.claim(items, _out());
        c.finalizedReady = true;
        markets.setClaimInputs(MID, 4, c);
        (ItemResult[] memory res,) = s.claim(items, _out());
        assertEq(res[0].stableAmt, 3.9375e18, "Hf 31.5 * 1/8");
        assertEq(res[0].unrigAmt, 65.625e18, "Hu * 1/8");
        assertEq(s.referralClaimedOf(MID, 7), 1 << 2, "bit for option 2");
        // `Settlement.referralItems` reads the option count n from the CREATOR inputs, which this test has not set;
        // without this n = 0 and every page is empty. Setting it makes the test measure the paging itself.
        ClaimInputs memory cn;
        cn.n = 3;
        markets.setClaimInputs(MID, 3, cn);
        (ReferralItem[] memory it, uint256 next) = s.referralItems(MID, address(this), 0, 2);
        assertEq(it.length, 2, "page 1");
        assertEq(next, 2, "next");
        (it, next) = s.referralItems(MID, address(this), 2, 5);
        assertEq(it.length, 1, "page 2");
        assertEq(next, 0, "end");
        assertTrue(it[0].claimed, "claimed flag");
        assertEq(it[0].fee, 3.9375e18, "fee shown regardless of claimed (Hf 31.5 * 1/8)");
        (it, next) = s.referralItems(MID, address(this), 1, 0);
        assertEq(next, 1, "count 0 -> next = from");
    }

    function test_claim_creator_fee_with_and_without_promo() public {
        _settledOption();
        ClaimInputs memory c;
        c.creator = CREATOR;
        c.n = 3;
        c.hasPromo = true;
        c.finalizedReady = true;
        c.promoDen = 8e36;
        c.promoNum = 3e36;
        markets.setClaimInputs(MID, 3, c);
        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(2, MID, 0, 0);
        (ItemResult[] memory pr,,) = s.previewClaim(CREATOR, items, _out());
        assertEq(pr[0].stableAmt, 114.1875e18, "cF 126 - ceil(Hf 31.5 * 3/8) = 126 - 11.8125");
        assertEq(pr[0].unrigAmt, 1903.125e18, "uC - ceil(Hu*3/8) = 2100 - 196.875");
        (pr,,) = s.previewClaim(address(this), items, _out());
        assertEq(uint256(pr[0].status), 2, "not creator -> NOTHING_OWED");
        c.hasPromo = false;
        markets.setClaimInputs(MID, 3, c);
        vm.prank(CREATOR);
        (ItemResult[] memory res,) = s.claim(items, _out());
        assertEq(res[0].stableAmt, 126e18, "full cF (40% of 315)");
        assertEq(res[0].unrigAmt, 2100e18, "full uC");
        assertEq(uint256(s.claimedOf(MID, CREATOR)), 4, "bit 4");
    }

    function test_claim_bond_shares() public {
        _settledOption();
        ClaimInputs memory c;
        c.creator = CREATOR;
        c.n = 3;
        c.bondEntries = 3;
        c.bondSharesKey = 2;
        c.userBondShares = 1;
        c.userBondTotal = 1;
        c.creatorBondBound = true;
        c.creatorBondOption = 1;
        markets.setClaimInputs(MID, 2, c);
        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(1, MID, 0, 0);
        (ItemResult[] memory res,) = s.claim(items, _out());
        assertEq(res[0].stableAmt, 150e18, "1 of 2 shares of 300 (3 x 100)");
        // not the creator: the CREATOR_BOND item owes nothing
        items[0] = ClaimItem(4, MID, 0, 0);
        (ItemResult[] memory pr,,) = s.previewClaim(address(this), items, _out());
        assertEq(uint256(pr[0].status), 2, "non-creator CREATOR_BOND -> NOTHING_OWED");

        // creator: BOND pays only the own (BOND_HOLDER) share; CREATOR_BOND pays only the creator share
        Entitlement memory en = s.entitlementOf(MID, CREATOR);
        assertEq(en.bondPart, 150e18, "entitlement: bondPart = BOND_HOLDER share only");
        assertEq(en.creatorBondPart, 150e18, "entitlement: creatorBondPart = creator share");
        items[0] = ClaimItem(1, MID, 0, 0);
        vm.prank(CREATOR);
        (res,) = s.claim(items, _out());
        assertEq(res[0].stableAmt, 150e18, "creator BOND item: own share only");
        (, uint8 role, uint256 amt) = markets.lastDebits(0);
        assertEq(uint256(role), 3, "BOND item debits BOND_HOLDER");
        assertEq(amt, 150e18, "BOND_HOLDER amount");
        assertEq(uint256(s.claimedOf(MID, CREATOR)), 2, "BOND item sets bit 2 only");

        items[0] = ClaimItem(4, MID, 0, 0);
        (pr,,) = s.previewClaim(CREATOR, items, _out());
        assertEq(uint256(pr[0].status), 0, "CREATOR_BOND still payable after BOND");
        vm.prank(CREATOR);
        (res,) = s.claim(items, _out());
        assertEq(res[0].stableAmt, 150e18, "creator CREATOR_BOND item: creator share only");
        (, role, amt) = markets.lastDebits(0);
        assertEq(uint256(role), 4, "CREATOR_BOND item debits CREATOR_BOND");
        assertEq(amt, 150e18, "CREATOR_BOND amount");
        assertEq(uint256(s.claimedOf(MID, CREATOR)), 2 | 8, "bits 2 and 8");

        // each item is claimed once
        (pr,,) = s.previewClaim(CREATOR, items, _out());
        assertEq(uint256(pr[0].status), 1, "CREATOR_BOND -> ALREADY_CLAIMED");
        items[0] = ClaimItem(1, MID, 0, 0);
        (pr,,) = s.previewClaim(CREATOR, items, _out());
        assertEq(uint256(pr[0].status), 1, "BOND -> ALREADY_CLAIMED");
        vm.prank(CREATOR);
        vm.expectRevert(NothingToClaim.selector);
        s.claim(items, _out());
    }

    /// The two bond items in one batch pay the same total as the former single BOND item:
    /// floor(userShares * pool / cnt) + floor(1 * pool / cnt), each floored on its own
    function test_claim_bond_items_together_same_total() public {
        _settledOption();
        ClaimInputs memory c;
        c.creator = CREATOR;
        c.n = 3;
        c.bondEntries = 7; // pool 700 (7 x 100)
        c.bondSharesKey = 3; // 700 / 3 does not divide: each share floors separately
        c.userBondShares = 2;
        c.userBondTotal = 2;
        c.creatorBondBound = true;
        c.creatorBondOption = 1;
        markets.setClaimInputs(MID, 2, c);
        uint256 holder = (uint256(2) * 700e18) / 3;
        uint256 creatorShare = uint256(700e18) / 3;
        ClaimItem[] memory items = new ClaimItem[](2);
        items[0] = ClaimItem(4, MID, 0, 0);
        items[1] = ClaimItem(1, MID, 0, 0);
        vm.prank(CREATOR);
        (ItemResult[] memory res, Receipt memory rc) = s.claim(items, _out());
        assertEq(res[0].stableAmt, creatorShare, "CREATOR_BOND share");
        assertEq(res[1].stableAmt, holder, "BOND_HOLDER share");
        assertEq(rc.stableTotal, holder + creatorShare, "batch total = old single-item total");
        assertEq(uint256(s.claimedOf(MID, CREATOR)), 2 | 8, "both bits set");
    }

    function test_claim_refund_gov_fail() public {
        markets.setSettleInputs(2, _inputs(5e36, 0));
        vm.warp(END + Windows.B168); // market 2 has no tally → zero votes → governance failure → BUY items refund
        ClaimInputs memory c;
        c.n = 3;
        c.netOwed = 250e18;
        markets.setClaimInputs(2, 1, c);
        ClaimItem[] memory items = new ClaimItem[](2);
        items[0] = _positionItem(2, 0);
        items[1] = _positionItem(2, 9); // in refund mode b ≠ 0 → nothing owed
        (ItemResult[] memory res,) = s.claim(items, _out());
        assertEq(res[0].stableAmt, 250e18, "netOwed");
        assertEq(uint256(res[1].status), 2, "NOTHING_OWED");
        (, uint8 role, uint256 amt) = markets.lastDebits(0);
        assertEq(uint256(role), 2, "REFUND role");
        assertEq(amt, 250e18, "amount");
    }

    function test_claim_invalid_items() public {
        _settledOption();
        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(5, MID, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(InvalidClaimItem.selector, uint256(0)));
        s.claim(items, _out());
        items[0] = ClaimItem(4, MID, 0, 1);
        vm.expectRevert(abi.encodeWithSelector(InvalidClaimItem.selector, uint256(0)));
        s.claim(items, _out());
        items[0] = ClaimItem(1, MID, 0, 1);
        vm.expectRevert(abi.encodeWithSelector(InvalidClaimItem.selector, uint256(0)));
        s.claim(items, _out());
        items[0] = ClaimItem(0, MID, 0, uint256(1) << 32);
        vm.expectRevert(abi.encodeWithSelector(InvalidClaimItem.selector, uint256(0)));
        s.claim(items, _out());
        items[0] = ClaimItem(0, MID, 1, 0);
        vm.expectRevert(abi.encodeWithSelector(InvalidClaimItem.selector, uint256(0)));
        s.claim(items, _out());
        items[0] = _positionItem(9, 0);
        vm.expectRevert(abi.encodeWithSelector(MarketNotFound.selector, uint256(9)));
        s.claim(items, _out());
    }

    function test_preview_equals_claim_batch() public {
        markets.setSettleInputs(MID, _inputs(5e36, 0));
        _lockGov(MID, 1);
        _setPositionWin();
        admin.setPromoter(address(this), 7);
        ClaimInputs memory c;
        c.n = 3;
        c.finalizedReady = true;
        c.promoDen = 8e36;
        c.promoWeight = 1e36;
        markets.setClaimInputs(MID, 4, c);
        ClaimItem[] memory items = new ClaimItem[](4);
        items[0] = _positionItem(MID, 0);
        items[1] = ClaimItem(3, MID, 0, 0);
        items[2] = ClaimItem(3, MID, 1, 0);
        items[3] = _positionItem(MID, 0); // duplicate in the same batch
        PayOut memory out = PayOut(true, false);
        (ItemResult[] memory pr, Receipt memory prc, PreviewBlock[] memory blocks) =
            s.previewClaim(address(this), items, out);
        assertEq(blocks.length, 0, "no blocks");
        (ItemResult[] memory cr, Receipt memory crc) = s.claim(items, out);
        for (uint256 i = 0; i < 4; ++i) {
            assertEq(uint256(pr[i].status), uint256(cr[i].status), "status");
            assertEq(pr[i].stableAmt, cr[i].stableAmt, "stable");
            assertEq(pr[i].unrigAmt, cr[i].unrigAmt, "unrig");
        }
        assertEq(uint256(cr[3].status), 1, "duplicate -> ALREADY_CLAIMED");
        assertEq(prc.stableTotal, crc.stableTotal, "stableTotal");
        assertEq(prc.usdcOut, crc.usdcOut, "usdcOut");
        assertEq(prc.stableDust, crc.stableDust, "dust");
        assertEq(prc.unrigTotal, crc.unrigTotal, "unrigTotal");
        // consecutive items of the same market merge by role: TRADER, TRADER_UNRIG, PROMOTER, PROMOTER_UNRIG, 4 in all
        assertEq(markets.lastDebitCount(), 4, "merged debits");
    }

    // ═════ `_push` runPos: one batch across two markets ═════

    /// `_push`: when `d.mid != x.runMid`, it sets `x.runMid = d.mid` and clears `x.runPos` (all 16 role slots).
    /// Switching markets must reset the cursors of all sixteen roles; otherwise a same-role debit of the next market
    /// is merged into the previous market's debit, and the money comes out of someone else's pool.
    ///
    /// `test_preview_equals_claim_batch` is a single-market batch (all four items are MID) and only covers the
    /// "adjacent same-role debits merge into one" half; with the `delete x.runPos` line removed it still passes.
    /// This test covers the other half: three BUY items `[MID, 2, MID]` with the same role (TRADER).
    function test_runPos_resets_across_markets_in_one_batch() public {
        // Each market gets its own, different inputs: the amounts must be distinguishable, or you cannot tell which
        // market a debit was booked to. `reserved == wBucket` ⇒ `mint == 0` (`mint = In.reserved − In.wBucket`),
        // so each BUY item yields exactly one TRADER debit; otherwise each would also carry a TRADER_UNRIG debit,
        // three items would give six, and the interleaving of two roles would muddy the runPos check.
        SettleInputs memory ia = _inputs(5e36, 0);
        ia.reserved = ia.wBucket;
        SettleInputs memory ib = _inputs(5e36, 0);
        ib.reserved = ib.wBucket;
        // The two markets' SettleOrders must differ too; otherwise a lazy settlement that pairs an order with the
        // wrong mid would pass either way: with two identical orders, the mix-up is invisible.
        ib.penaltyPool = 250e18;
        markets.setSettleInputs(MID, ia);
        markets.setSettleInputs(2, ib);
        _lockGov(MID, 1);
        voting.setTally(2, 10, false, 1);

        ClaimInputs memory cA;
        cA.creator = CREATOR;
        cA.n = 3;
        cA.posPrincipal = 400e18;
        cA.posWeight = 2e36;
        markets.setClaimInputs(MID, 0, cA);

        ClaimInputs memory cB;
        cB.creator = CREATOR;
        cB.n = 3;
        cB.posPrincipal = 100e18; // differs from A, so the two markets' debit amounts can be told apart
        cB.posWeight = 1e36;
        markets.setClaimInputs(2, 0, cB);

        ClaimItem[] memory items = new ClaimItem[](3);
        items[0] = _positionItem(MID, 0);
        items[1] = _positionItem(2, 0); // switch market
        items[2] = _positionItem(MID, 7); // switch back; `b` is the position key's pid, a different key from item 1
        (ItemResult[] memory res, Receipt memory rc) = s.claim(items, _out());

        // Non-degeneracy preconditions
        assertEq(uint256(res[0].status), 0, "precondition: item 1 PAID, otherwise there is no _push at all");
        assertEq(uint256(res[1].status), 0, "precondition: item 2 PAID");
        assertEq(uint256(res[2].status), 0, "precondition: item 3 PAID");

        uint256 n = markets.lastDebitCount();
        assertEq(n, 3, "three separate debits: merging them into 1 books market 2's money to market 1's pool");

        (uint256 m0, uint8 r0, uint256 x0) = markets.lastDebits(0);
        (uint256 m1, uint8 r1, uint256 x1) = markets.lastDebits(1);
        (uint256 m2, uint8 r2, uint256 x2) = markets.lastDebits(2);
        assertEq(m0, MID, "debit 1 booked to market 1");
        assertEq(m1, 2, "debit 2 must be booked to market 2: this assertion catches the runPos defect");
        assertEq(m2, MID, "debit 3 booked back to market 1");
        assertEq(uint256(r0), 1, "role = TRADER");
        assertEq(uint256(r1), 1, "role = TRADER");
        assertEq(uint256(r2), 1, "role = TRADER");

        assertTrue(x0 > 0 && x1 > 0, "precondition: both amounts are nonzero");
        assertTrue(
            x1 != x0, "precondition: the two markets' amounts must differ, or you cannot tell where a debit was booked"
        );
        assertEq(x2, x0, "debit 3 has the same market and inputs as debit 1, so the same amount");
        assertEq(rc.stableTotal, x0 + x1 + x2, "receipt total == sum of the three debits");
        assertEq(rc.unrigTotal, 0, "precondition: mint == 0, so no TRADER_UNRIG: these three debits are all of them");

        // market 2 is lazily settled in this batch: its applySettlement really happened
        (uint256 stakeA,,,,,,,) = markets.lastOrder(MID);
        (uint256 stakeB,,,,,,,) = markets.lastOrder(2);
        assertTrue(stakeB > 0, "precondition: market 2 was settled in this batch, not earlier");
        assertTrue(stakeA != stakeB, "precondition: the two orders must differ, or an order/mid mix-up would go unseen");
    }

    // ═════ Zero winners: record fields and SettleOrder ═════

    /// Zero winners:
    /// `fee = ⌊gross·15/100⌋`; `cF, sF, tF, Hf` take the shares below;
    /// `r.{Hf, cF} = …` (`D = Gw = Hu = uB = uC = 0`; the promoter's `Hf` is still paid, `Hu` is 0, nothing minted),
    /// `o = {stake: sF, treasury: tF, zeroWinnerRest: gross − fee,
    ///        bondToTreasury: (In.bondSharesW == 0) ? pool : 0}` (`mint = 0`, the reservation released in full).
    /// Shares: `cF` 40%, `sF` 40%, `tF` 20%, `Hf` 10%; the Founding Team gets none, zero winners included.
    /// `gross = totalPrincipal + penaltyPool` (WP Ch.2); `pool = bondEntries·BOND`.
    ///
    /// `test_mode_ZERO_WINNER` (SettleModes.t.sol) runs the real path and asserts who can and cannot claim; this test
    /// asserts the record's nine fields and the eight SettleOrder slots, which tells two wrong implementations apart:
    /// `zeroWinnerRest` set to `gross` (protocol fee paid twice) and `Hf` set to 0 (the promoter is paid nothing).
    ///
    /// The penalty pool is deliberately `100e18 + 13`, so `fee = 465e18 + 1` is not a multiple of 5 and the three
    /// shares sum to 1 wei less than `fee`; only then is the "dust of ≤ 3 wei stays in the pool" check not vacuous
    /// (with a gross that divides evenly it always holds).
    /// The expected values are packed into a struct: eight `lastOrder` return values plus six expected values in one
    /// function would hit the legacy backend's 16-slot stack limit (`Stack too deep`).
    struct ZwExp {
        uint256 gross;
        uint256 fee;
        uint256 cF;
        uint256 sF;
        uint256 tF;
        uint256 Hf;
    }

    /// All computed in the test, none taken from the implementation. Shares:
    /// `cF` 40%, `sF` 40%, `tF` 20%, `Hf` 10%; `fee = ⌊gross·15/100⌋`;
    /// `gross = totalPrincipal + penaltyPool` (WP Ch.2).
    function _zwExp() internal pure returns (ZwExp memory e) {
        e.gross = 3000e18 + 100e18 + 13;
        e.fee = (e.gross * 15) / 100; // = 465e18 + 1 (protocol fee 15%)
        e.cF = (e.fee * 40) / 100;
        e.sF = (e.fee * 40) / 100;
        e.tF = (e.fee * 20) / 100;
        e.Hf = (e.fee * 10) / 100; // promoter 10%
    }

    function _assertZwOrder(ZwExp memory e) internal view {
        (
            uint256 stake,
            uint256 treasury,
            uint256 zwr,
            uint256 mintVault,
            uint256 mintTreasury,
            uint256 mintTeam,
            uint256 b2t,
            uint256 cb2t
        ) = markets.lastOrder(MID);
        assertEq(stake, e.sF, "o.stake = sF");
        assertEq(treasury, e.tF, "o.treasury = tF");
        assertEq(zwr, e.gross - e.fee, unicode"o.zeroWinnerRest = gross − fee");
        assertEq(mintVault, 0, "mint = 0");
        assertEq(mintTreasury, 0, "mint = 0");
        assertEq(mintTeam, 0, "mint = 0");
        assertEq(b2t, 100e18, unicode"bondSharesW == 0 → whole bond pool to the treasury (pool = 1·BOND = 100)");
        assertEq(cb2t, 0, "zero winners do not forfeit the creator's 100");
        // identity: the total fund pool net of the protocol fee (WP Ch.4, "5. Special Cases")
        assertEq(zwr + e.fee, e.gross, "zero-winner rest + protocol fee == total fund pool");
        assertEq(stake + treasury, e.sF + e.tF, "staking plus treasury (the team gets none)");
    }

    function test_zero_winner_record_and_order() public {
        SettleInputs memory i = _inputs(0, 0);
        i.wPrincipal = 0; // ← this is what makes it zero winners
        i.penaltyPool = 100e18 + 13; // fee = 465e18 + 1 does not divide evenly: dust == 1
        markets.setSettleInputs(MID, i);
        _lockGov(MID, 1); // leader = 1 ≠ n = 3, not Void
        s.settle(MID);

        ZwExp memory e = _zwExp();
        // Literal anchors: the formula-computed expected values are pinned again with hand-worked numbers, in case
        // the formula and the implementation are wrong in the same way
        assertEq(e.fee, 465e18 + 1, unicode"anchor: fee = ⌊(3100e18 + 13) × 15 / 100⌋ = 465e18 + 1");
        assertEq(e.cF, 186e18, unicode"anchor: cF = ⌊fee × 40%⌋ = 186e18");
        assertEq(e.sF, 186e18, unicode"anchor: sF = ⌊fee × 40%⌋ = 186e18");
        assertEq(e.tF, 93e18, unicode"anchor: tF = ⌊fee × 20%⌋ = 93e18");
        assertEq(e.Hf, 46.5e18, unicode"anchor: Hf = ⌊fee × 10%⌋ = 46.5e18");
        (SettleRecord memory r, bool settled,) = s.record(MID);
        assertTrue(settled, "settled");
        assertEq(uint256(r.mode), 2, "precondition: really zero winners; otherwise the whole test runs against OPTION");
        assertEq(uint256(r.w), 1, "w");
        assertEq(r.cF, e.cF, unicode"cF = ⌊fee·40%⌋");
        assertEq(r.Hf, e.Hf, unicode"Hf = ⌊fee·10%⌋: the promoter's share is still paid");
        assertEq(r.D, 0, "D = 0");
        assertEq(r.Gw, 0, "Gw = 0");
        assertEq(r.Hu, 0, "Hu = 0 (nothing minted)");
        assertEq(r.uB, 0, "uB = 0");
        assertEq(r.uC, 0, "uC = 0");
        assertTrue(
            r.cF > 0 && r.Hf > 0, "precondition: cF / Hf expected values are nonzero, else they match unwritten fields"
        );
        assertEq(
            e.fee - (e.cF + e.sF + e.tF),
            1,
            "precondition: the dust really exists (with an evenly dividing gross the dust check is vacuous)"
        );

        _assertZwOrder(e);
    }

    // ═════ entitlementOf ═════

    function test_entitlementOf_before_and_after_settle() public {
        markets.setSettleInputs(MID, _inputs(5e36, 0));
        _setPositionWin();
        Entitlement memory e = s.entitlementOf(MID, address(this));
        assertEq(uint256(e.mode), 0, "unlocked -> mode 0");
        _lockGov(MID, 1);
        e = s.entitlementOf(MID, address(this)); // locked but not yet settled: computed on the fly
        assertEq(uint256(e.mode), 1, "mode OPTION");
        assertEq(e.principalPart, 400e18, "principal");
        assertEq(e.profitPart, 714e18, "profit 1785 * 2/5");
        assertEq(e.unrigPart, 5880e18, "unrig 14700 * 2/5");
        s.settle(MID);
        Entitlement memory e2 = s.entitlementOf(MID, address(this));
        assertEq(e2.profitPart, e.profitPart, "same after settle");
        assertEq(uint256(e2.claimedBits), 0, "bits");
    }

    /// The preview block table can reach k + 1 entries: one per item (all items here are invalid) plus one for
    /// `PayOut`. If the allocated length is less than k + 1, the last write goes out of range and this test fails.
    function test_previewClaim_blocks_reach_k_plus_1() public view {
        uint256 k = 5;
        ClaimItem[] memory items = new ClaimItem[](k);
        for (uint256 i = 0; i < k; ++i) {
            items[i] = ClaimItem(255, 0, 0, 0);
        }
        (,, PreviewBlock[] memory blocks) = s.previewClaim(address(this), items, PayOut(true, true));
        assertEq(blocks.length, k + 1, "block table length = k + 1");
    }

    function test_lock_slot_preimage() public view {
        assertEq(s.lockSlot(), keccak256("unrig.lock.settlement"), "G-2b");
    }
}
