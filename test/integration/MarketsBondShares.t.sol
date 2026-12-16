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

/// # The bond pool is split by shares on the correct option (WP Ch.4, "Bond Pool Settlement Rules")
///
/// Catches two defects:
///   · in `Markets.claimInputs`,
///     `c.userBondShares = userBondShares[mid][user][key]` → `userBondTotal[mid][user]`
///   · `bondShares[mid][option] += 1;` removed from `bindCreatorBond`
///
/// ## What the whitepaper says (WP Ch.4, "Bond Pool Settlement Rules")
///   · Funding: bond pool = the creator's initial bond + all later reporters' bonds + all challengers' bonds.
///   · Winners split: everyone who backed the final correct result shares the whole bond pool in proportion to the
///     bond pool shares they hold.
///   · Individual payout = (individual shares ÷ total shares on the correct option) × total bond pool.
///   · Losers forfeit: everyone who backed a wrong option forfeits their bond, which becomes the winners' gain.
///
/// Read together, these give three things, each with its own test here:
///   (a) The numerator is the individual's shares on the correct option: shares on the wrong side are not in the
///       numerator (they are forfeited);
///   (b) The denominator is the total shares on the correct option. The pool includes the creator's bond, and the
///       creator backs the option they reported, so that share must also count toward the option's shares;
///   (c) Σ individual payouts == the total pool, not a wei more or less.
///
/// ## How each defect breaks this
///   · Numerator switched to `userBondTotal` (all of the user's shares in this market, across options).
///     Then "buying every option" is a sure profit: put one bond on every option, and whichever wins, the numerator is
///     all of the shares, inflating the ratio to `all shares ÷ correct-option shares`. The bond pool is over-claimed,
///     and those who backed the correct option (the creator included) get nothing (`MarketPoolShort(mid, BOND)` in
///     `payClaims`). In this fixture the attacker posts 200 (two bonds) and should get back only 150 (a loss of 50,
///     the forfeit); the defective version lets them take 300 (a net gain of 100, eating the creator's share too).
///   · The creator's share left out of the denominator. The denominator drops from 2 to 1, everyone's ratio doubles,
///     Σ claimed = 2 × pool, and the last claimant gets nothing.
///
/// ## Approach
/// All expected values are computed here from fixture counts using the rules above; none are read from the contract:
///   `POOL   = ENTRIES × 100` (`BOND = 100e18`)
///   `ENTRIES = 1 (creator) + 2 (BOB's two challenges) = 3`
///   `W_SHARES = 1 (creator, bound to option 0) + 1 (BOB's bond on option 0) = 2` (the denominator)
///   `BOB's payout = 1 × POOL ÷ 2 = 150e18`, `creator's payout = 1 × POOL ÷ 2 = 150e18`
/// These counts are fixed by the call sequence this test sets up, not read back from `bondShares`.
///
/// ## Non-degeneracy
/// · BOB must hold a share on both the correct option and a wrong one; otherwise `userBondShares == userBondTotal`,
///   both numerator readings give the same number, and the whole file would pass either way. Guarded by the
///   precondition test `test_premise_the_attacker_really_bought_both_sides`;
/// · The denominator must be > 1; otherwise one share fewer does not necessarily change `⌊·⌋`. A precondition test
///   guards `W_SHARES == 2`;
/// · The creator must really be bound to the winning option; otherwise that share is not in the denominator anyway
///   and the denominator defect cannot show.
/// The preconditions themselves do not catch the defects.
///
/// ## One assertion per test
contract MarketsBondSharesTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B); // "buys every option" on the bond side: one bond each on options 0 and 1
    address constant CAROL = address(0xCA401); // trader on option 0 (so the mode is OPTION, not zero winners)
    address constant DAVE = address(0xDA4E); // trader on option 1

    uint256 constant T0 = 1_700_000_000;
    uint256 constant BUY = 1_000e18;

    /// Each bond is 100 USDC (`BOND`): WP Ch.3; WP Ch.4, "Backup Reporting Period (12 – 108 hours)" and
    /// "Closing Challenge Period (108 – 120 hours)"
    uint256 constant BOND_FACE = 100e18;

    // ----- The three counts behind the payout formula, all fixed by the call sequence in `_bondRace()` -----
    /// Pool = the creator's initial 1 bond + 2 later report / challenge bonds (BOB once on option 1, once on option 0)
    uint256 constant ENTRIES = 3;
    uint256 constant POOL = ENTRIES * BOND_FACE; // = 300e18
    /// Total shares on winning option 0: the creator's bound 1 + BOB's 1 on option 0
    uint256 constant W_SHARES = 2;
    /// BOB's shares on the winning option (the other one is on option 1 and is forfeited)
    uint256 constant BOB_W_SHARES = 1;
    /// The creator's shares on the winning option (set by `bindCreatorBond`)
    uint256 constant CREATOR_W_SHARES = 1;
    /// BOB's total shares (including the wrong one): used only by the preconditions and the "buying every option must
    /// not profit" test
    uint256 constant BOB_TOTAL_SHARES = 2;

    /// Individual payout = (individual shares ÷ total shares on the correct option) × total bond pool
    /// (WP Ch.4, "Bond Pool Settlement Rules")
    uint256 constant BOB_TAKE_EXP = (BOB_W_SHARES * POOL) / W_SHARES; // = 150e18
    uint256 constant CREATOR_TAKE_EXP = (CREATOR_W_SHARES * POOL) / W_SHARES; // = 150e18

    uint8 constant WIN = 0; // final correct result
    uint8 constant LOSE = 1; // the side BOB got wrong

    uint40 START;
    uint40 END;
    uint256 mid;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        fund(BOB);
        fund(CAROL);
        fund(DAVE);

        START = uint40(T0);
        END = uint40(T0 + 30 days);
        mid = createMarket(CREATOR, 0, START, END, 4);

        // Principal on both sides: the final result is OPTION (with winners), not the zero-winner branch
        vm.prank(CAROL);
        markets.buyIn(mid, WIN, BUY, address(0), PayIn.STABLE);
        vm.prank(DAVE);
        markets.buyIn(mid, LOSE, 2 * BUY, address(0), PayIn.STABLE);
    }

    /// Sets up the bond race; this call sequence fixes which option each of the three bonds lands on:
    ///   E+1h  creator reports 0      → `bindCreatorBond(0)`: the 100 posted at creation is bound to option 0
    ///                                  (the creator's initial bond)
    ///   E+2h  BOB challenges with 1  → pays 100, on the wrong side
    ///   E+3h  BOB challenges with 0  → pays another 100, on the right side (this is "buying every option")
    ///   E+16h nothing else happens; locally locked on option 0 (`deadlineAt = E+15h`)
    ///
    /// Each `challenge` switches the published result to the new option and extends the deadline by 12 hours;
    /// `contested` stays false, so the option of the last challenge is the final result.
    function _bondRace() internal {
        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        outcome.report(mid, WIN, PayIn.STABLE);

        vm.warp(uint256(END) + 2 hours);
        vm.prank(BOB);
        outcome.challenge(mid, LOSE, PayIn.STABLE);

        vm.warp(uint256(END) + 3 hours);
        vm.prank(BOB);
        outcome.challenge(mid, WIN, PayIn.STABLE);

        vm.warp(uint256(END) + 16 hours);
    }

    function _lockedOnWin() internal {
        _bondRace();
        (uint8 st, uint8 res,,) = outcome.resolution(mid);
        assertEq(uint256(st), uint256(uint8(Status.LOCKED)), "precondition: locked");
        assertEq(uint256(res), uint256(WIN), "precondition: the correct result is option 0");
    }

    /// Claims one item, tolerating a revert of the whole call, and measures only cash: once a defective version has
    /// drained the pool, later claimants hit `MarketPoolShort(mid, BOND)`, and the test should fail on the amount, not
    /// on a revert.
    function _claimCash(address who, uint8 kind) internal returns (uint256 got) {
        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(kind, mid, 0, 0);
        uint256 b0 = stable.balanceOf(who);
        vm.prank(who);
        (bool ok,) = address(settlement)
            .call(
                abi.encodeWithSignature(
                    "claim((uint8,uint256,uint256,uint256)[],(bool,bool))", items, PayOut(false, false)
                )
            );
        ok;
        got = stable.balanceOf(who) - b0;
    }

    /// Everything one person gets from the bond pool: claims both BOND (bonds posted separately) and CREATOR_BOND
    /// (the creator's bond)
    function _claimBond(address who) internal returns (uint256) {
        return _claimCash(who, uint8(ItemKind.BOND)) + _claimCash(who, uint8(ItemKind.CREATOR_BOND));
    }

    // ===== Preconditions: they only show the fixture is non-degenerate and do not catch the defects =====

    /// The attacker really bought both sides. The numerator defect hinges on this: in a fixture where
    /// `userBondShares[BOB][0] == userBondTotal[BOB]`, both readings give the same number and the file would pass
    /// either way. This reads `bondHead.userBondTotal` and the 1 counted by this test itself; the defect is in the
    /// `claimInputs` line and does not touch these two numbers, so this test still passes on the defective version.
    function test_premise_the_attacker_really_bought_both_sides() public {
        _lockedOnWin();
        assertEq(markets.bondHead(mid, BOB).userBondTotal, BOB_TOTAL_SHARES, "precondition: BOB posted 2 bonds");
        assertTrue(
            BOB_TOTAL_SHARES != BOB_W_SHARES,
            unicode"precondition: total shares ≠ right-side shares, so the two readings differ"
        );
        assertEq(markets.bondOption(mid, BOB, LOSE).userBondShares, 1, "precondition: 1 of them is on the wrong side");
    }

    /// The pool really is the three bonds the funding rule gives (WP Ch.4, "Bond Pool Settlement Rules"), so the `POOL`
    /// constant holds.
    function test_premise_pool_is_the_three_bonds_of_the_whitepaper() public {
        _lockedOnWin();
        assertEq(markets.marketView(mid).bondEntries, ENTRIES, "precondition: pool = creator's 1 + 2 later bonds");
        assertEq(POOL, ENTRIES * BOND_FACE, unicode"precondition: pool total = bond count × 100");
        assertEq(POOL, 300e18, unicode"anchor: three bonds × 100 = 300");
        assertEq(BOB_TAKE_EXP, 150e18, unicode"anchor: 1/2 × 300 = 150");
    }

    /// The creator's 100 really is bound to the winning option; only then can "the creator's share left out of the
    /// denominator" show.
    function test_premise_creator_bond_is_bound_to_the_winning_option() public {
        _lockedOnWin();
        assertTrue(markets.marketView(mid).creatorBondBound, "precondition: creator bond is bound");
        assertEq(uint256(markets.marketView(mid).creatorBondOption), uint256(WIN), "precondition: bound to the winner");
    }

    /// It really is the share-based branch (OPTION), not governance failure, which refunds at face value.
    function test_premise_mode_is_OPTION_the_share_based_branch() public {
        _lockedOnWin();
        _claimCash(CAROL, uint8(ItemKind.POSITION)); // triggers settlement
        (SettleRecord memory r,,) = settlement.record(mid);
        assertEq(uint256(r.mode), uint256(uint8(Mode.OPTION)), "precondition: OPTION mode (split by shares)");
        assertEq(uint256(r.w), uint256(WIN), "precondition: the correct option is option 0");
    }

    // ===== The denominator of the payout formula =====

    /// (1) Total shares on the correct option == 2.
    /// The pool includes the creator's initial bond, and everyone who backed the final correct result splits the pool
    /// by shares (WP Ch.4, "Bond Pool Settlement Rules"). The creator backs exactly the option they reported, so
    /// that share must count toward the option's shares; otherwise the creator is in a numerator but not in the
    /// denominator, and Σ ratios > 1.
    /// Without `bondShares[mid][option] += 1` in `bindCreatorBond`, this gives 1.
    function test_winning_option_share_count_includes_the_creator() public {
        _lockedOnWin();
        ClaimInputs memory c = markets.claimInputs(mid, BOB, uint8(InputKind.BOND), WIN, 0);
        assertEq(c.bondSharesKey, W_SHARES, "total shares on the correct option = creator's 1 + challenger's 1");
    }

    /// (2) The same thing asserted again on the structured view (`bondOption` is separate code from `claimInputs`; both
    /// must be right, or the shares the frontend shows disagree with how the money is actually split).
    function test_bondOption_view_also_counts_the_creator_share() public {
        _lockedOnWin();
        assertEq(
            markets.bondOption(mid, CREATOR, WIN).bondShares,
            W_SHARES,
            "the creator's share counts toward option 0's shares"
        );
    }

    /// (3) The losing side's share count is not inflated along the way. (Control: shows the 2 in (1) does not come
    /// from "+1 everywhere")
    function test_losing_option_share_count_is_untouched() public {
        _lockedOnWin();
        assertEq(markets.bondOption(mid, BOB, LOSE).bondShares, 1, "control: option 1 holds only BOB's share");
    }

    // ===== The numerator of the payout formula =====

    /// (4) The numerator counts only the shares on the correct option.
    /// The payout divides individual shares by the total shares on the correct option, and everyone who backed a wrong
    /// option forfeits their bond (WP Ch.4, "Bond Pool Settlement Rules"). Together: the share on option 1 must
    /// not appear in the numerator for option 0.
    /// The `userBondTotal` version gives 2 here.
    function test_numerator_counts_only_shares_on_the_winning_option() public {
        _lockedOnWin();
        ClaimInputs memory c = markets.claimInputs(mid, BOB, uint8(InputKind.BOND), WIN, 0);
        assertEq(
            c.userBondShares,
            BOB_W_SHARES,
            "numerator counts only the right-side share; the wrong-side share is forfeited"
        );
    }

    /// (5) The creator's `userBondShares` is 0.
    /// The creator's share goes through `creatorBondBound / creatorBondOption` and is not recorded in
    /// `userBondShares`. The `userBondTotal` version also gives 0 here, so this test does not catch the numerator
    /// defect; it is the control for (4): it shows the 1 in (4) is BOB's right-side share, not "1 for anyone who has a
    /// share".
    function test_control_creator_has_no_ordinary_bond_share() public {
        _lockedOnWin();
        ClaimInputs memory c = markets.claimInputs(mid, CREATOR, uint8(InputKind.BOND), WIN, 0);
        assertEq(c.userBondShares, 0, "control: the creator's share goes through creatorBond, not userBondShares");
    }

    // ===== Cash actually paid: the multiply-divide of the payout formula =====

    /// (6) A holder of one right-side share actually receives (1 ÷ 2) × pool == 150e18.
    /// Both defective versions give 300e18 (the whole pool) here:
    ///   · numerator 1→2, ratio 2/2;
    ///   · denominator 2→1, ratio 1/1.
    function test_bond_holder_cash_equals_the_whitepaper_figure() public {
        _lockedOnWin();
        assertEq(
            _claimBond(BOB),
            BOB_TAKE_EXP,
            unicode"payout = (individual shares ÷ total shares on the correct option) × total pool"
        );
    }

    /// (7) The creator's share is also paid by the payout formula, and is still claimable after the other holder has
    /// claimed.
    /// Kept separate from (6): with only (6), "BOB over-claimed" cannot be told apart from "BOB claimed correctly but
    /// others cannot claim". Under both defective versions BOB drains the whole pool first and this test gets 0.
    ///
    /// The first step is deliberately not `assertEq(…, BOB_TAKE_EXP)`: as an equality assertion, a defective version
    /// would fail this test on that precondition, and the assertion that actually catches the defect ("the creator
    /// cannot claim") would never run, so the test would fail for the wrong reason. Here it only has to be nonzero: a
    /// defective version gives 300e18, still nonzero, so the failure always lands on the assertion below.
    function test_creator_bond_cash_survives_after_the_other_holder_claimed() public {
        _lockedOnWin();
        assertTrue(
            _claimBond(BOB) > 0, "precondition: the right-side holder claimed first (nonzero only, amount not compared)"
        );
        assertEq(
            _claimBond(CREATOR), CREATOR_TAKE_EXP, "the creator's share is also split by shares and must be claimable"
        );
    }

    /// (8) Conservation: once the two right-side holders have claimed, the pool is split exactly, not a wei more.
    /// The expected value `POOL` comes only from the bond count × 100, unrelated to the ratios in (6) and (7).
    ///
    /// This test still passes under both defects: the `bondPaid ≤ bondEntries·BOND` cap in `payClaims` stops BOB's
    /// over-claim exactly at the pool total (BOB takes all 300, the creator 0, and the sum is still 300). The cap
    /// prevents "the contract is drained" but not "the wrong people are paid", so this test shows conservation and
    /// does not catch these two defects; (6), (7) and (9) do. It is kept so that "who took it" and "how much was taken
    /// in total" are checked separately.
    function test_the_two_winners_split_exactly_the_whole_pool() public {
        _lockedOnWin();
        uint256 a = _claimBond(BOB);
        uint256 b = _claimBond(CREATOR);
        assertEq(a + b, POOL, "those who backed the correct result split the whole bond pool, no more, no less");
    }

    /// (9) "Buying every option" must lose money (the forfeit really applies).
    /// BOB pays 2 × 100 = 200 and by the payout formula gets back only 150: the 100 on the wrong side is forfeited and
    /// comes back only in part, through BOB's share of the larger pool.
    /// The numerator defect lets BOB take 300: every extra option bought is a sure profit, which is the full damage
    /// of that defect.
    function test_buying_every_option_must_never_be_profitable() public {
        _lockedOnWin();
        assertLe(
            _claimBond(BOB),
            BOB_TOTAL_SHARES * BOND_FACE - 1,
            "a holder on both sides must get back less than they put in, or buying every option is a sure profit"
        );
    }

    /// (10) Positive control: the buy-in side still pays out as usual.
    /// This test passes under both defective versions: it shows the failures above do not come from claims being
    /// blocked altogether.
    function test_control_the_winning_trader_still_gets_paid() public {
        _lockedOnWin();
        assertTrue(_claimCash(CAROL, uint8(ItemKind.POSITION)) > 0, "control: the winning trader still gets paid");
    }
}
