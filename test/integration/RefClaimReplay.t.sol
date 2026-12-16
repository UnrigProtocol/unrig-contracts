// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {PayIn, PayOut, ClaimItem, ItemResult, ItemKind, ItemStatus, Status} from "../../src/interfaces/UnrigTypes.sol";

/// Promoter claim bits: no double claims (the `already` check for REFERRAL items in `Settlement._owed`).
///
/// Claim-bit table `refClaimed[mid][pid]`: bit i = "(promoter pid, option i) claimed".
/// The first step of `_owed` is the claim-bit check (checked first): if the bit is set, the item is
/// `ALREADY_CLAIMED` and neither debit is produced.
///
/// An implementation that sets `already = false` there lets the same promoter claim the same `(market, option)`
/// again and again. Each call takes one more share from `Hf` (the promoter share of the option pool, 10% of the
/// protocol fee) and from `Hu` (the $UNRIG pool share, 2.5% of minting; both WP Ch.7), with no limit on the
/// number of calls. The attacker pays nothing, can replay without limit, and pulls the funds out actively.
/// The option pool's total budget is exactly `gross` (see `test_replay_starves_the_winning_trader_principal`), so
/// every overpayment comes out of the later legitimate claimers; once the pool is drained, even principal can no
/// longer be claimed (WP Ch.2).
///
/// This file uses the real Settlement and the real Markets (the 13 real contracts of `Live`) and measures money
/// and status codes, not bitmap values.
///
/// ----- Where the expected values come from (not from the implementation) -----
/// The fixture is deliberately symmetric: the two options each receive one equal buy-in at the same moment, both
/// attributed to the same promoter P1, and nobody exits. Since both accumulators are deterministic functions of
/// (W_i, G):
///   `T_0 == T_1`, `D_0 == D_1 == 0`, `Wp_i == W_i == X`,
///   `promoDen = Σ_i (W_i·T_i − D_i) + efroz = 2·X·T`,
///   P1's `promoWeight` on either option `= Wr·T − Sr + Er = X·T`,
/// so the ratio is exactly 1/2. This 1/2 comes from the fixture's symmetry, not from reading the contract.
/// The promoter share can then be computed straight from the whitepaper:
///   `gross = totalPrincipal + penaltyPool = 2X + 0` (WP Ch.2)
///   `profit = gross − wPrincipal = X` (WP Ch.2)
///   `fee = ⌊profit·15/100⌋` (WP Ch.2)
///   `Hf = ⌊fee·10/100⌋` (WP Ch.2; WP Ch.7)
///   `pFee = ⌊Hf · promoWeight ÷ promoDen⌋ = ⌊Hf/2⌋` (WP Ch.7)
/// The symmetry is written as precondition assertions, which would pass either way; what catches the defect is
/// the single value or status assertion in each test.
///
/// ----- One catching assertion per test -----
/// With several assertions in one test, a defective implementation could fail at the first and the rest would
/// never run. Each `test_` below has exactly one assertion that catches the defect.
contract RefClaimReplayTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B); // option 0 (the eventual winner)
    address constant CAROL = address(0xCA401); // option 1
    address constant P1 = address(0x9201); // the only promoter, with weight on both options

    uint256 constant T0 = 1_700_000_000;
    /// Buy-in amount on each option; the two must be equal (the source of the symmetry)
    uint256 constant X = 1_000e18;

    uint40 START;
    uint40 END;
    uint256 mid;
    uint32 pid1;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        fund(BOB);
        fund(CAROL);

        vm.prank(P1);
        admin.registerPromoter();
        pid1 = admin.promoterId(P1);

        START = uint40(T0);
        END = uint40(T0 + 60 days);
        mid = createMarket(CREATOR, 0, START, END, 3);

        // Same moment, equal amounts, same promoter: the two options' (W, Wp, T, tI, GI, D, Dp) are identical.
        // The same moment is half of the symmetry: one second apart and T is no longer equal, so the 1/2 ratio
        // no longer holds.
        vm.warp(T0 + 1 hours);
        vm.prank(BOB);
        markets.buyIn(mid, 0, X, P1, PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(mid, 1, X, P1, PayIn.STABLE);
    }

    // ===== Fixture =====

    /// Report option 0 as the winner, lock, and finalize both used options (the referral and creator-fee items
    /// require `finalizedReady`)
    function _ready() internal {
        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        outcome.report(mid, 0, PayIn.STABLE);
        vm.warp(uint256(END) + 14 hours);
        (uint8 st,,,) = outcome.resolution(mid);
        assertEq(uint256(st), uint256(uint8(Status.LOCKED)), "precondition: locked");
        markets.finalizeOption(mid, 0);
        markets.finalizeOption(mid, 1);
        assertTrue(markets.marketView(mid).finalizedReady, "precondition: both used options finalized");
        _assertSymmetric();
    }

    /// Non-degeneracy precondition: the fixture really is symmetric and the ratio really is 1/2.
    /// These are not catching assertions; they only show that the premise of the 1/2 expected value holds.
    function _assertSymmetric() internal view {
        assertEq(markets.marketView(mid).totalPrincipal, 2 * X, "precondition: total principal == 2X");
        assertEq(markets.marketView(mid).penaltyPool, 0, "precondition: nobody exited, penalty pool is 0");
        assertEq(markets.marketView(mid).efroz, 0, "precondition: no frozen weight");
        uint256 w0 = markets.promoterOption(mid, P1, 0).weight;
        uint256 w1 = markets.promoterOption(mid, P1, 1).weight;
        assertTrue(w0 > 0, "precondition: P1 has weight on option 0");
        assertEq(w1, w0, "precondition: equal promoter weight on both options (symmetric fixture)");
        assertEq(markets.weightView(mid).promoDen, w0 + w1, "precondition: denominator = sum of the two, ratio 1/2");
    }

    // ===== Expected values: all computed from the whitepaper, none taken from the implementation =====

    /// `fee = ⌊(gross − wPrincipal)·15/100⌋`; `gross = 2X` (WP Ch.2)
    function _fee() internal pure returns (uint256) {
        uint256 gross = 2 * X;
        uint256 profit = gross - X; // wPrincipal = principal on winning option 0 = X
        return (profit * 15) / 100;
    }

    /// The promoter's protocol-fee share on one option = `⌊Hf/2⌋` (WP Ch.2; WP Ch.7)
    function _expRef() internal pure returns (uint256) {
        uint256 Hf = (_fee() * 10) / 100;
        return Hf / 2;
    }

    /// Winning trader (BOB holds the only position on option 0, `posWeight == Gw`, so takes all of `D`):
    /// `principal + D = X + (profit − fee) = 2X − fee` (WP Ch.1, "1.1 Risk Duration Integral (T_acc)"; WP Ch.2)
    function _expTrader() internal pure returns (uint256) {
        return 2 * X - _fee();
    }

    // ===== Claims =====

    struct Got {
        uint256 stableGot;
        uint256 unrigGot;
    }

    function _refItems(uint8 a) internal view returns (ClaimItem[] memory items) {
        items = new ClaimItem[](1);
        items[0] = ClaimItem(uint8(ItemKind.REFERRAL), mid, a, 0);
    }

    /// `tolerant`: under a correct implementation the second claim is rejected as a whole with `NothingToClaim`
    /// (nothing in the batch is claimable). These tests measure money, not how the call fails, so the revert is
    /// swallowed and only the balance changes are checked.
    function _claimItems(address who, ClaimItem[] memory items, bool tolerant) internal returns (Got memory g) {
        uint256 s0 = stable.balanceOf(who);
        uint256 u0 = unrig.balanceOf(who);
        vm.prank(who);
        if (tolerant) {
            try settlement.claim(items, PayOut(false, false)) {} catch {}
        } else {
            settlement.claim(items, PayOut(false, false));
        }
        g.stableGot = stable.balanceOf(who) - s0;
        g.unrigGot = unrig.balanceOf(who) - u0;
    }

    function _claimRef(address who, uint8 a, bool tolerant) internal returns (Got memory) {
        return _claimItems(who, _refItems(a), tolerant);
    }

    function _claimOne(address who, uint8 kind, uint256 a, uint256 b, bool tolerant) internal returns (Got memory) {
        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(kind, mid, a, b);
        return _claimItems(who, items, tolerant);
    }

    // ===== Test A | Positive baseline: the first claim pays exactly the whitepaper amount =====

    /// This test does not catch the defect (the defect only overpays on the second claim); it is the baseline for
    /// the tests below. It shows the path really pays out per WP Ch.7, so the 0 on a second claim is not because
    /// the path never pays at all.
    function test_first_referral_claim_equals_whitepaper_formula() public {
        _ready();
        assertTrue(_expRef() > 0, "precondition: expected value nonzero, otherwise 0 == 0 is vacuous");
        uint256 got = _claimRef(P1, 0, false).stableGot;
        assertEq(
            got, _expRef(), unicode"WP Ch.7: pFee = ⌊Hf × promoWeight ÷ promoDen⌋; the ratio here is exactly 1/2"
        );
    }

    // ===== Test B | A second claim on the same (market, option) pays not a single wei =====

    /// This is the pinning test. Once bit a of `refClaimed[mid][pid]` is set, every later item for the same
    /// `(pid, a)` is `ALREADY_CLAIMED` and produces neither debit.
    /// An implementation with `already = false` pays another ⌊Hf/2⌋ here.
    function test_second_claim_on_the_same_option_pays_nothing() public {
        _ready();
        uint256 first = _claimRef(P1, 0, false).stableGot;
        assertTrue(first > 0, "precondition: the first claim did pay, otherwise a 0 on the second proves nothing");
        uint256 second = _claimRef(P1, 0, true).stableGot;
        assertEq(second, 0, "claim bit already set: the second claim must pay not a single wei");
    }

    // ===== Test C | The status of the second claim must be ALREADY_CLAIMED =====

    /// Uses `previewClaim` (never reverts, shares `_owed` with `claim`). It reads the stored claim bits, so if the
    /// bit is not checked the status comes back as `PAID`.
    function test_second_claim_status_is_ALREADY_CLAIMED() public {
        _ready();
        assertTrue(_claimRef(P1, 0, false).stableGot > 0, "precondition: first claim done");
        (ItemResult[] memory res,,) = settlement.previewClaim(P1, _refItems(0), PayOut(false, false));
        assertEq(
            uint256(res[0].status),
            uint256(uint8(ItemStatus.ALREADY_CLAIMED)),
            "claim bits are checked first; an already-claimed item's status can only be 1"
        );
    }

    // ===== Test D | The second claim must not move a wei out of the pool =====

    /// The same thing measured from the pool's side: Markets' settlement-asset balance is identical to the wei
    /// before and after the replay.
    function test_second_claim_leaves_the_pool_balance_untouched() public {
        _ready();
        assertTrue(_claimRef(P1, 0, false).stableGot > 0, "precondition: first claim done");
        uint256 poolBefore = stable.balanceOf(address(markets));
        assertTrue(poolBefore > 0, "precondition: the pool still has funds to drain");
        _claimRef(P1, 0, true);
        assertEq(
            stable.balanceOf(address(markets)), poolBefore, "WP Ch.7: a replay takes no second share from the pool"
        );
    }

    // ===== Test E | The $UNRIG share can also be claimed only once =====

    /// The promoter's two debits are `PROMOTER` (`Hf`, option pool) and `PROMOTER_UNRIG` (`Hu`, $UNRIG pool,
    /// 2.5% of minting, WP Ch.7). Watching only the settlement asset would miss the latter: once `Hu` is drained,
    /// `m.unrigPaid > m.unrigIn` and the traders' share (WP Ch.6, "Distribution") cannot be paid either.
    function test_second_claim_pays_no_extra_unrig() public {
        _ready();
        uint256 firstAt = _claimRef(P1, 0, false).unrigGot;
        assertTrue(firstAt > 0, "precondition: the first claim did pay $UNRIG");
        uint256 secondAt = _claimRef(P1, 0, true).unrigGot;
        assertEq(secondAt, 0, "WP Ch.7, 2.5% of minting: the Hu share can also be claimed only once");
    }

    // ===== Test F | Positive control: the bitmap is per option, not all-or-nothing =====

    /// After option 0 is claimed, the same promoter still gets the full share on option 1 (WP Ch.7).
    /// This test passes on the defective implementation too; it rules out an implementation that passes the
    /// tests above only by blocking every referral claim after the first.
    function test_other_option_still_pays_after_the_first_is_claimed() public {
        _ready();
        assertTrue(_claimRef(P1, 0, false).stableGot > 0, "precondition: option 0 already claimed");
        uint256 g1 = _claimRef(P1, 1, false).stableGot;
        assertEq(g1, _expRef(), unicode"one bit per option: the other option still pays the full ⌊Hf/2⌋");
    }

    // ===== Literal anchors: the formula-computed expected values pinned again with hand-computed numbers =====

    /// X = 1000: profit pool 1000, protocol fee 15% = 150, Hf 10% = 15, one option's promoter share ⌊15/2⌋ = 7.5;
    /// winning trader = 2X − fee = 1850
    function test_premise_expectation_literals() public pure {
        assertEq(_expRef(), 7.5e18, unicode"anchor: ⌊(1000 × 15% × 10%) / 2⌋ = 7.5");
        assertEq(_expTrader(), 1850e18, unicode"anchor: 2000 − 150 = 1850");
    }

    // ===== Test G | Violates WP Ch.2: the replayed overpayment comes out of the trader's principal =====

    /// The option pool's total budget is exactly `gross`, and the legitimate claims add up to exactly `gross`
    /// (WP Ch.2; WP Ch.7):
    ///   `sF + tF = 60%·fee` leaves at settlement (the Founding Team takes no share of the protocol fee),
    ///   the promoter takes `⌊Hf/2⌋` on each of the two options, the creator `cF − Hf` (numerator == denominator
    ///   here), and the winning trader `X + (profit − fee)`; the four add up to exactly `gross`, not a wei more.
    /// So the replayed overpayment can only be covered by the last claimer: they hit `MarketPoolShort` and cannot
    /// even claim their principal (WP Ch.2). This test puts that claimer last and asserts their principal + profit.
    function test_replay_starves_the_winning_trader_principal() public {
        _ready();
        assertTrue(_claimRef(P1, 0, false).stableGot > 0, "precondition: option 0 promoter share claimed normally");
        _claimRef(P1, 0, true); // <- replay; pays nothing under a correct implementation
        assertTrue(_claimRef(P1, 1, false).stableGot > 0, "precondition: option 1 promoter share claimed normally");
        // The creator claims the net amount; only the trader's share is left in the pool
        _claimOne(CREATOR, uint8(ItemKind.CREATOR_FEE), 0, 0, false);
        uint256 got = _claimOne(BOB, uint8(ItemKind.POSITION), 0, pid1, true).stableGot;
        assertEq(
            got,
            _expTrader(),
            "WP Ch.2: the option pool covers exactly what is owed; a replayed share comes out of the trader's principal"
        );
    }
}
