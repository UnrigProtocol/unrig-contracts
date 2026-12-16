// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {
    PayIn,
    PayOut,
    ClaimItem,
    ItemKind,
    Mode,
    Status,
    SettleRecord,
    InputKind,
    ClaimInputs
} from "../../src/interfaces/UnrigTypes.sol";

/// # Refund basis: `netOwed = paid in − already taken out`
/// (WP Ch.8, "Economic Consequences of Void"; WP Ch.4, "Timeline Overview"; WP Ch.5, "Governance Failure")
///
/// Catches two defects:
///   · write side: `um[mid][msg.sender] -= r.net` in `Markets._exitMkt` with an extra `- r.penalty` at the end
///   · read side: `c.netOwed = um[mid][user]` in `Markets.claimInputs` → `um[mid][user] / 2`
///
/// ## What the whitepaper says
/// The three final results use the same wording:
///   · Void (WP Ch.8, "Economic Consequences of Void"): position holders get their
///     principal back in full, penalties already paid by early exiters are refunded too, no protocol fee is taken
///     and no $UNRIG is minted.
///   · no result by hour 168 (WP Ch.4, "Timeline Overview"): position holders get their principal back in full and
///     penalties already paid by early exiters are refunded too.
///   · governance failure (WP Ch.5, "Governance Failure"): the same wording.
/// So the refund = what this user paid into this market − what they have already taken out.
/// That always equals principal still in the market + penalties already paid, and the contract keeps this one number
/// in `um[mid][user]` (per the comment on `ClaimInputs.netOwed`: the refund is netOwed alone; adding paid penalties
/// on top would refund them twice).
///
/// ## Why test it
/// The single number `um` can be wrong in two independent places:
///   · write side: on exit, only the net proceeds `r.net` may be taken off `um`.
///     Taking `r.penalty` off as well leaves `um` at exactly paid in − h: a user who exits in full ends with `um` = 0,
///     and the penalty he paid stays in the pool forever with nobody able to claim it (contradicts WP Ch.2: everything
///     owed stays claimable with no time limit).
///   · read side: `claimInputs` passes `um` to Settlement as is. Divided by 2, everyone gets only half back.
///
/// ## Approach
/// No expected value is taken from the implementation.
///   · `H`, `BUY_BOB`, `BUY_CAROL` are fixture inputs set by this file;
///   · `PEN_EXP` / `NET_EXP` are decimal constants computed offline with the three fixed-point steps below
///     (the same constants appear in `test/integration/MarketsExitCash.t.sol`, which checks the cash received on exit;
///      this file checks the ledger after the exit, so the two do not overlap). That they really are the
///     WP Ch.1, "1.2 Early Exit and Penalty Pricing" value is checked independently by
///     `test_premise_constants_sit_inside_the_whitepaper_band` against high-precision endpoints computed offline;
///   · the expected values that catch the defects are `PEN_EXP`, `BUY_CAROL` and `H`:
///       BOB exits in full ⇒ principal still in = 0 ⇒ `netOwed = penalty paid = PEN_EXP`;
///       CAROL never exits ⇒ penalty paid = 0 ⇒ `netOwed = principal = BUY_CAROL`;
///       the conservation tests are cleaner still: exit cash + refund == paid in, and the expected value is the
///       fixture input `H` itself.
///
/// ## Non-degeneracy
/// · The penalty must be non-zero, otherwise the extra `- r.penalty` subtracts 0 and the whole file would pass either
///   way, so the other side must hold principal in the fixture (`B = M − W ≠ 0`);
/// · `PEN_EXP != NET_EXP`, `PEN_EXP != H`, `PEN_EXP != BUY_CAROL`,
///   otherwise refunding the penalty, the net proceeds or the principal give numbers that cannot be told apart.
/// The premise tests only show the fixture is not degenerate; on their own they do not catch the defect.
///
/// ## One assertion per test
/// A defective build fails on the first assertion, and later assertions in the same test never run. Each test has
/// exactly one assertion that catches the defect.
contract MarketsRefundOwedTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B); // buys into option 0, exits in full early (pays a penalty)
    address constant CAROL = address(0xCA401); // buys into option 1, never moves
    address constant REPORTER = address(0x4E90); // backup reporter, reports Void

    uint256 constant T0 = 1_700_000_000;
    uint256 constant WAD = 1e18;

    // ───── Fixture inputs (all set by this test) ─────
    uint256 constant BUY_BOB = 100e18;
    /// Deliberately carries a 1207 wei remainder so that both `⌈⌉` roundings (ratio and penalty) are exercised
    uint256 constant BUY_CAROL = 300_000_000_000_000_001_207;
    uint256 constant H = 100e18; // BOB exits in full

    uint256 constant M_EXP = 400_000_000_000_000_001_207; // M = sum of the two principals
    uint256 constant W_EXP = 100e18; // W₀ = principal on option 0
    uint256 constant B_EXP = 300_000_000_000_000_001_207; // B = M − W (WP Ch.1, "1.2 Early Exit and Penalty Pricing")

    // ══════════════════════════════════════════════════════════════════════
    // Expected values: all computed offline, none taken from the implementation
    //   WP Ch.1, "1.2 Early Exit and Penalty Pricing": net proceeds = h − B·ln( M / (M − h) )
    //   Three fixed-point steps (rounding direction fixed for each):
    //     ratio = ⌈ M·1e18 / (M − h) ⌉      = 1333333333333333332
    //     ln    = lnWad(ratio) + EPS_LN     =  287682072451780928   (EPS_LN = 2)
    //     pen   = ⌈ B·ln / 1e18 ⌉           = 86304621735534278748
    //     net   = h − pen                   = 13695378264465721252
    // ══════════════════════════════════════════════════════════════════════
    uint256 constant PEN_EXP = 86_304_621_735_534_278_748;
    uint256 constant NET_EXP = 13_695_378_264_465_721_252;
    /// Exact value B·ln(M/(M−h)) = 86304621735534278277.24…, rounded up
    uint256 constant PEN_LO = 86_304_621_735_534_278_278;
    /// Exact value + B·EPS_LN/1e18 (≈ +600 wei), rounded up: the farthest point EPS_LN allows
    uint256 constant PEN_HI = 86_304_621_735_534_278_878;

    /// The Void / governance-failure refund: BOB exited in full ⇒ principal still in is 0 ⇒ refund = penalty paid
    uint256 constant REFUND_BOB_EXP = PEN_EXP;
    /// CAROL never exited ⇒ refund = principal
    uint256 constant REFUND_CAROL_EXP = BUY_CAROL;

    uint40 START;
    uint40 END;
    uint256 midV; // ends in Void (WP Ch.8, "Economic Consequences of Void")
    uint256 midG; // ends in governance failure (WP Ch.4, "Timeline Overview"; WP Ch.5, "Governance Failure")

    /// Cash BOB actually received when exiting each market (balance difference, measured in setUp).
    /// Used only by the conservation tests: `cash + refund == paid in`, where the right-hand side is the fixture
    /// input `H`, not a number from the implementation.
    uint256 bobExitCashV;
    uint256 bobExitCashG;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        fund(BOB);
        fund(CAROL);
        fund(REPORTER);

        START = uint40(T0);
        END = uint40(T0 + 30 days);
        midV = _mk();
        midG = _mk();

        // Wait a few days before exiting so T / G actually advance; otherwise only the degenerate
        // "buy and exit in the same block" path is covered
        vm.warp(T0 + 5 days);
        bobExitCashV = _exitFull(midV);
        bobExitCashG = _exitFull(midG);
    }

    /// Creates a market and makes the two buy-ins. Both markets get identical inputs, so the Void and
    /// governance-failure branches share the same expected values.
    function _mk() internal returns (uint256 mid) {
        mid = createMarket(CREATOR, 0, START, END, 3);
        vm.prank(BOB);
        markets.buyIn(mid, 0, BUY_BOB, address(0), PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(mid, 1, BUY_CAROL, address(0), PayIn.STABLE);
    }

    /// BOB exits in full; returns the cash actually received (settlement-asset balance after minus before)
    function _exitFull(uint256 mid) internal returns (uint256 got) {
        uint256 b0 = stable.balanceOf(BOB);
        vm.prank(BOB);
        markets.exit(mid, 0, 0, H, 0, PayOut(false, false));
        got = stable.balanceOf(BOB) - b0;
    }

    // ───── Reaching the two final results ─────

    /// Void (WP Ch.8, "Economic Consequences of Void"): a backup reporter reports `option == n` during hours 12 to 108,
    /// nobody challenges, and the result locks 12 hours later
    function _toVoid() internal {
        vm.warp(uint256(END) + 20 hours);
        vm.prank(REPORTER);
        outcome.report(midV, 3, PayIn.STABLE); // n == 3 is Void (WP Ch.4, "5. Special Cases")
        vm.warp(uint256(END) + 33 hours);
        (uint8 st, uint8 res,,) = outcome.resolution(midV);
        assertEq(uint256(st), uint256(uint8(Status.LOCKED)), "premise: locked");
        assertEq(uint256(res), 3, "premise: the result is Void");
    }

    /// Governance failure (WP Ch.4, "Timeline Overview"; WP Ch.5, "Governance Failure"): nobody reports and nobody
    /// votes, so the market fails on its own once `E + 168h` has passed
    function _toGovFail() internal {
        vm.warp(uint256(END) + 168 hours + 1);
        (uint8 st,,,) = outcome.resolution(midG);
        assertEq(uint256(st), uint256(uint8(Status.GOV_FAILED)), "premise: governance failure");
    }

    // ───── Claim one item, tolerating a whole-batch revert; only the cash is measured ─────
    //
    // With `netOwed` changed to 0, the batch is rejected as a whole with `NothingToClaim`.
    // These tests measure the cash, not the way the call fails, so the revert is swallowed and only the balance
    // difference is read: a defective build then fails on the `assertEq(amount, expected)` value assertion,
    // not on a revert.
    function _claimPositionCash(address who, uint256 mid) internal returns (uint256 got) {
        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(uint8(ItemKind.POSITION), mid, 0, 0);
        uint256 b0 = stable.balanceOf(who);
        vm.prank(who);
        (bool ok,) = address(settlement)
            .call(
                abi.encodeWithSignature(
                    "claim((uint8,uint256,uint256,uint256)[],(bool,bool))", items, PayOut(false, false)
                )
            );
        ok; // success is not what these tests judge; the cash is
        got = stable.balanceOf(who) - b0;
    }

    // ══════════════ Premises: only show the fixture is not degenerate; they do not catch the defect ══════════════

    /// The pricing inputs are the three numbers the constants assume; the other side holds principal ⇒ the penalty
    /// is non-zero. If this test fails, every expected value below is void, so it has to hold first.
    function test_premise_pricing_inputs_are_what_the_constants_assume() public view {
        assertEq(M_EXP - W_EXP, B_EXP, unicode"premise: B = M − W");
        assertTrue(
            B_EXP != 0,
            unicode"premise: the other side holds principal ⇒ penalty non-zero, so the extra subtraction is not of 0"
        );
        assertEq(BUY_BOB + BUY_CAROL, M_EXP, "premise: M is the sum of the two principals");
        assertEq(
            uint256(markets.marketView(midG).totalPrincipal),
            M_EXP - H,
            "premise: after the full exit M holds only the other side's principal"
        );
    }

    /// The expected constant really is the WP Ch.1, "1.2 Early Exit and Penalty Pricing" value, not copied back from
    /// the implementation. EPS_LN = 2 (in units of 1e-18), so `pen` can only fall in the band from the exact value
    /// rounded up (`PEN_LO`) to the exact value + B·2/1e18 rounded up (`PEN_HI`), about 600 wei wide; both endpoints
    /// were computed offline to 80 decimal digits.
    function test_premise_constants_sit_inside_the_whitepaper_band() public pure {
        assertGe(PEN_EXP, PEN_LO, "penalty must not be below the exact whitepaper value rounded up");
        assertLe(PEN_EXP, PEN_HI, "penalty must not exceed the farthest point EPS_LN allows");
        assertTrue(
            PEN_EXP > PEN_LO && PEN_EXP < PEN_HI,
            "premise: inside the band and not on an edge, so a wrong endpoint would also show"
        );
    }

    /// The three expected values differ pairwise, so the different wrong refund bases can be told apart.
    ///   · `PEN_EXP == H`       ⇒ refunding the penalty and refunding the amount paid in look the same;
    ///   · `PEN_EXP == NET_EXP` ⇒ refunding the penalty and refunding the net proceeds look the same;
    ///   · `PEN_EXP == 0`       ⇒ the extra subtraction subtracts 0 and the file would pass either way.
    function test_premise_expected_values_are_not_degenerate() public pure {
        assertTrue(PEN_EXP > 0, "premise: penalty non-zero");
        assertTrue(
            PEN_EXP != H && PEN_EXP != NET_EXP, "premise: the refund differs from both the amount paid in and the net"
        );
        assertEq(NET_EXP + PEN_EXP, H, "premise: the two constants agree, net + pen == h");
        assertTrue(
            REFUND_CAROL_EXP != REFUND_BOB_EXP,
            "premise: the two users' refunds differ, so a one-size-fits-all implementation shows"
        );
    }

    /// The exit itself went as expected: BOB received exactly the net proceeds computed offline
    /// (h − penalty, WP Ch.1, "1.2 Early Exit and Penalty Pricing").
    /// (In `MarketsExitCash.t.sol` this is the assertion that catches the defect; here it is only a premise: if it
    ///  fails, the whole exit path is wrong and the ledger this file checks means nothing.)
    function test_premise_exit_leg_paid_the_net() public view {
        assertEq(bobExitCashV, NET_EXP, unicode"premise: exit cash = h − penalty");
    }

    // ══════════════ Write side: the ledger ══════════════

    /// (1) `um` is reduced by the net proceeds only. After a full exit, what is left on the ledger is exactly the
    /// penalty he paid.
    ///
    /// Penalties already paid by early exiters are refunded too (WP Ch.8, "Economic Consequences of Void";
    /// WP Ch.4, "Timeline Overview"; WP Ch.5, "Governance Failure")
    /// ⇒ `netOwed = principal still in + penalty paid = 0 + PEN_EXP`.
    /// An implementation doing `um -= (r.net + r.penalty)` gives 0 here: his 86.3e18 penalty can never be recovered.
    function test_netOwed_after_full_exit_equals_the_penalty_paid() public view {
        assertEq(markets.userMarketView(midV, BOB), REFUND_BOB_EXP, "netOwed = principal still in (0) + penalty paid");
    }

    /// (2) For a user who never exited, the ledger holds the principal untouched
    /// (WP Ch.8, "Economic Consequences of Void").
    /// Kept apart from (1): with (1) alone, `um` being wrong everywhere and only the exit branch being wrong cannot be
    /// told apart.
    function test_netOwed_of_a_never_exited_trader_is_the_principal() public view {
        assertEq(markets.userMarketView(midV, CAROL), REFUND_CAROL_EXP, unicode"never exited ⇒ netOwed = principal");
    }

    // ══════════════ Read side: the single number ══════════════

    /// (3) `claimInputs` hands `netOwed` over unchanged.
    /// The `REFUND` kind reads only the slot `um[mid][user]` and must not apply any factor to it.
    /// An implementation returning `um / 2` gives half here.
    function test_claimInputs_refund_hands_over_netOwed_verbatim() public view {
        ClaimInputs memory c = markets.claimInputs(midV, BOB, uint8(InputKind.REFUND), 0, 0);
        assertEq(c.netOwed, REFUND_BOB_EXP, "REFUND hands over netOwed unchanged, with no discount");
    }

    /// (4) On the same read path, a user who never exited gets the whole principal.
    function test_claimInputs_refund_for_a_never_exited_trader() public view {
        ClaimInputs memory c = markets.claimInputs(midV, CAROL, uint8(InputKind.REFUND), 0, 0);
        assertEq(c.netOwed, REFUND_CAROL_EXP, "a user who never exited is refunded the whole principal");
    }

    // ══════════════ Cash actually paid: Void (WP Ch.8, "Economic Consequences of Void") ══════════════

    /// (5) On Void, a user who exited early receives exactly the penalty they paid
    /// (WP Ch.8, "Economic Consequences of Void").
    /// Measured as a balance difference, not the `previewClaim` quote: the quote and the payout share `_entitled`, so
    /// when that is wrong they agree to the wei.
    function test_VOID_exiter_refund_cash_equals_the_penalty_he_paid() public {
        _toVoid();
        assertEq(
            _claimPositionCash(BOB, midV), REFUND_BOB_EXP, "penalties already paid by early exiters are refunded too"
        );
    }

    /// (6) On Void, a user who never exited gets the full principal back
    /// (WP Ch.8, "Economic Consequences of Void").
    function test_VOID_untouched_trader_gets_the_full_principal_back() public {
        _toVoid();
        assertEq(_claimPositionCash(CAROL, midV), REFUND_CAROL_EXP, "position holders get the full principal back");
    }

    /// (7) Conservation: exit cash + refund == what he originally paid in.
    /// The expected value here is the fixture input `H` itself and does not depend on the offline constant `PEN_EXP`
    /// at all: even if `PEN_EXP` were ever copied wrong, this test still holds.
    /// Principal refunded in full plus penalties refunded (WP Ch.8, "Economic Consequences of Void") is exactly this
    /// equation; the two defects give `NET_EXP` (write side, 86.3e18 short) and `NET_EXP + PEN/2` (read side, 43.2e18
    /// short).
    function test_VOID_exit_cash_plus_refund_returns_the_whole_stake() public {
        _toVoid();
        uint256 refund = _claimPositionCash(BOB, midV);
        assertEq(bobExitCashV + refund, H, "after Void this user must not lose a single wei");
    }

    /// (8) Pool side: once both users have claimed, the option pool is exactly drained.
    /// Any refund shortfall would stay stuck in the contract forever with nobody able to claim it (contradicts
    /// WP Ch.2). This test checks the same thing from the pool side: in a correct implementation the settlement asset
    /// left in Markets is only the bond portion (`bondEntries · BOND`).
    function test_VOID_option_pool_is_exactly_drained_after_both_refunds() public {
        _toVoid();
        _claimPositionCash(BOB, midV);
        _claimPositionCash(CAROL, midV);
        // Under Void the bond pool goes elsewhere and is a separate ledger from the option pool (payClaims caps the
        // two separately); this asserts only the option pool: amount paid from the option pool == its whole balance
        assertEq(
            uint256(markets.marketView(midV).optionPoolPaid),
            uint256(markets.marketView(midV).totalPrincipal) + markets.marketView(midV).penaltyPool,
            "after the Void refunds the option pool is empty; nothing is stuck in the contract"
        );
    }

    // ═════ Cash actually paid: governance failure (WP Ch.4, "Timeline Overview"; WP Ch.5, "Governance Failure") ═════

    /// (9) Both governance-failure passages also state explicitly that penalties already paid by early exiters are
    /// refunded, the same as for Void. This test asserts exactly that.
    function test_GOVFAIL_exiter_refund_cash_equals_the_penalty_he_paid() public {
        _toGovFail();
        assertEq(_claimPositionCash(BOB, midG), REFUND_BOB_EXP, "governance failure also refunds the penalty paid");
    }

    /// (10) Governance failure: a user who never exited gets the full principal back.
    function test_GOVFAIL_untouched_trader_gets_the_full_principal_back() public {
        _toGovFail();
        assertEq(_claimPositionCash(CAROL, midG), REFUND_CAROL_EXP, "position holders get the full principal back");
    }

    /// (11) Conservation under governance failure, same form as (7); the expected value is again only the fixture
    /// input.
    function test_GOVFAIL_exit_cash_plus_refund_returns_the_whole_stake() public {
        _toGovFail();
        uint256 refund = _claimPositionCash(BOB, midG);
        assertEq(bobExitCashG + refund, H, "after governance failure this user must not lose a single wei");
    }

    /// (12) The mode really is GOV_FAIL and was not swallowed by another branch: checked via the settlement record.
    /// (This test passes under both defects; it shows the failures above do not come from the whole path taking the
    ///  wrong branch.)
    function test_GOVFAIL_mode_is_what_we_think_it_is() public {
        _toGovFail();
        _claimPositionCash(CAROL, midG); // triggers settlement
        (SettleRecord memory r,,) = settlement.record(midG);
        assertEq(uint256(r.mode), uint256(uint8(Mode.GOV_FAIL)), "control: this branch really is governance failure");
    }
}
