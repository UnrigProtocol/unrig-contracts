// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {PayIn, PayOut, InputKind} from "../../src/interfaces/UnrigTypes.sol";

/// Absolute values of the two accumulators, and of the four profit-split inputs they feed.
///
/// ───── Why this file ─────
/// The three-level checks in `MarketsPricing.t.sol` are all "sum of the lower level == upper-level aggregate"
/// (`Σ_key P == o.W`, `Σ_key D == o.D`, `Σ_pid Sr == o.Dp`), and the `Σ_key posWeight == Gw` check in
/// `ClaimKeys.t.sol` likewise takes numerator and denominator from the same source. All three levels read the same
/// `T_i` and the same `G`: halve the slope of `G`, or drop the core `−1/M` term of `T` entirely, and the three levels
/// are wrong together and still equal to the wei.
///
/// So this file takes no expected value from the implementation: every `*_EXP` below is a decimal constant computed
/// offline from WP Ch.1, "1.1 Risk Duration Integral (T_acc)", in the style of `_zwExp()` in `Settlement.t.sol`.
/// Offline, two independent routes compute each value:
///   (A) the fixed-point recurrence (each segment rounded down on its own): the constants hard-coded below;
///   (B) an exact piecewise rational integral with `fractions.Fraction`: gives these constants a band of exact
///       values; see `test_premise_constants_match_the_exact_rational_integral`.
/// Neither route calls or reads any contract.
///
/// ───── Where the expected values come from (formula by formula) ─────
/// WP Ch.1, "1.1 Risk Duration Integral (T_acc)":
///   `G` per-second increment = SCALE ÷ M                         (M = current total principal of the market)
///   `T_i` per-second increment = (1 − p_i) ÷ W_i = 1/W_i − 1/M  → split into two accumulators:
///     `syncGlobal(t)`:   `G += ⌊(t − tG)·SCALE / M⌋`                                       (round down)
///     `syncOption(i,t)`: `inc = ⌊(t − tI)·SCALE / W_i⌋`, `T_i += max(inc − (G − GI_i), 0)`  (round down)
///   personal profit weight = `P·T(end) − D`, `D = Σ over buy-ins of principal × entry snapshot`
/// WP Ch.1 and WP Ch.2: `t = min(block.timestamp, endTime)`; both accumulators freeze once the market expires
/// WP Ch.2: `Gw = W_w·T_w(end) − D_w`
/// WP Ch.7: `promoDen = Dtotal + Efroz` (includes the losing side, and for early exits the part frozen at exit time)
///          `promoNum = Pprom + EfrozP`
///
/// ───── Five defects this file catches ─────
///  · `/ p` → `/ (2 * p)` in `MarketAcc.gAt` (behind `_gAt`): the slope of `G` halves → `dg` halves → every option's
///                `T` grows by an extra amount. Early entrants get relatively more, late entrants less.
///                `test_at_end_equals_the_offline_integral_of_scale_over_M` fails (G off by a factor of 2).
///  · `uint256 dg = g - gi;` → `dg = 0` in `MarketAcc.tAt` (behind `_tAt`): the `−1/M` term of the core identity
///                disappears, `p` has no effect at all, and the side with the larger share of principal still gets
///                full weight. `test_winner_option_T_at_end...` fails.
///  · `− o.D` → `− o.Dp` in `settleInputs.wWeight`: the WP Ch.1 / WP Ch.2 denominator subtracts the wrong term, `Gw`
///                is inflated, and every winner gets less. `test_settle_inputs_gw...` fails (the fixture deliberately
///                makes `D ≠ Dp`).
///  · `raw − d` → `raw + d` in `claimInputs`: the entry snapshot is added instead of subtracted, Σ personal weights
///                ≫ `Gw`, the first claimers take all the profit and later ones are blocked by `MarketPoolShort`
///                forever. `test_claim_inputs_pos_weight...` fails.
///  · `promoDen = dTotal + efroz` without the `+ efroz` (WP Ch.7): the creator path's denominator is missing a
///                piece, the two paths disagree, and part of `Hf` is never claimed. Each of the four read paths has
///                its own test, so changing any one line fails.
///
/// ───── Fixture design (every choice is there to avoid degeneracy) ─────
/// One market with 3 options and a 365-day window; four buy-ins + one partial exit + two wrap-ups:
///   `T0`        BOB   → option 0, 100e18, no promoter       (`T = 0` at this moment, entry snapshot 0)
///   `T0`        CAROL → option 1, 300e18, no promoter       (unequal sides → `p ≠ 1/2`, so `p` really matters)
///   `t1`        DAVE  → option 0, 50e18 + 777, with promoter (non-zero snapshot → `Dp ≠ 0`)
///   `t2`        BOB   → option 0, 25e18 + 1000003, no promoter (this buy-in makes `D ≠ Dp`, so `− o.D` → `− o.Dp`
///                                                       shows; it also gives BOB's key `d ≠ 0`, so `raw − d` →
///                                                       `raw + d` shows)
///   `t3`        CAROL exits 120e18 + 4321 from option 1  (this exit makes `Efroz ≠ 0`, so dropping `+ efroz` shows)
///   `END`       one wrap-up for each of the two used options (the `Dtotal` of WP Ch.7)
/// All three moments are deliberately odd numbers of seconds (`+7h+13`, `+3h+271`, `+11h+59`)
/// so that `(t − tG)·SCALE % M == 0` cannot leave the round-downs in `G` and `T` untested.
/// Nobody ever buys option 2 (`usedCount == 2`): this shows that unused options take no part in the wrap-up, and it
/// keeps `nf ≡ 2` in the closed-form integral.
///
/// ───── One assertion per test ─────
/// A defective build reverts or fails on the first assertion, and later assertions in the same test never run.
/// Each `test_` below has exactly one assertion that catches the defect; the non-degeneracy premises have their own
/// tests, and the premise assertions do not catch the defect on their own.
contract MarketsAccrualTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant DAVE = address(0xDA7E);
    address constant PROMO = address(0x9201);

    uint256 constant T0 = 1_700_000_000;
    /// SCALE (= `W_SCALE`). Hard-coded as 1e36 here rather than taken from `UnrigTypes`:
    /// the expected constants were computed offline with this number, so this file must own the value.
    uint256 constant W_SCALE_EXP = 1e36;

    // ───── Fixture inputs (set by this test) ─────
    uint256 constant BUY_BOB_0 = 100e18;
    uint256 constant BUY_CAROL_1 = 300e18;
    uint256 constant BUY_DAVE_0 = 50e18 + 777;
    uint256 constant BUY_BOB_0B = 25e18 + 1_000_003;
    uint256 constant EXIT_CAROL_1 = 120e18 + 4_321;

    uint256 constant T1 = T0 + 30 days + 7 hours + 13;
    uint256 constant T2 = T0 + 90 days + 3 hours + 271;
    uint256 constant T3 = T0 + 150 days + 11 hours + 59;
    uint256 constant TEND = T0 + 365 days;

    // ══════════════════════════════════════════════════════════════════════
    // Expected values: all computed offline from the whitepaper,
    // replaying the fixed-point recurrence segment by segment in integer arithmetic.
    // ══════════════════════════════════════════════════════════════════════

    /// `G(END) = Σ_seg ⌊Δt·SCALE / M_seg⌋` (derived from WP Ch.1, "1.1 Risk Duration Integral (T_acc)", which itself
    /// only defines M)
    uint256 constant G_END_EXP = 81_220_520_377_439_909_366_368;

    /// `T_0(END)`, `T_1(END)`: `Σ_seg max(⌊Δt·SCALE/W_i⌋ − ΔG, 0)` (WP Ch.1, "1.1 Risk Duration Integral (T_acc)")
    uint256 constant T0_END_EXP = 115_125_495_336_845_028_660_709;
    uint256 constant T1_END_EXP = 65_091_348_511_448_981_994_604;

    /// The two buy-ins with a non-zero snapshot: `T_0(t1)`, `T_0(t2)` (the entry snapshot of WP Ch.1,
    /// "1.1 Risk Duration Integral (T_acc)")
    uint256 constant SNAP_DAVE_EXP = 19_629_097_500_000_000_000_000;
    uint256 constant SNAP_BOB2_EXP = 42_606_244_166_666_666_507_971;

    /// Option 0's totals on the three levels at wrap-up time
    uint256 constant W0_END_EXP = 175_000_000_000_001_000_780;
    uint256 constant D0_END_EXP = 2_046_610_979_166_709_284_323_069_156_666_507_970_523_913;
    uint256 constant DP0_END_EXP = 981_454_875_000_000_015_251_808_757_500_000_000_000_000;

    /// WP Ch.2: `Gw = W_w·T_w(end) − D_w`
    uint256 constant GW_EXP = 18_100_350_704_781_285_946_594_229_051_101_275_093_829_107;

    /// BOB's two values on the option-0, no-promoter key, and his personal weight (WP Ch.1,
    /// "1.1 Risk Duration Integral (T_acc)")
    uint256 constant BOB_P_EXP = 125_000_000_000_001_000_003;
    uint256 constant BOB_D_EXP = 1_065_156_104_166_709_269_071_260_399_166_507_970_523_913;
    uint256 constant BOB_POSW_EXP = 13_325_530_812_939_034_439_358_077_931_872_687_824_458_214;

    /// Weight frozen at exit (`froz = h·T_i − dD`; CAROL's key has `D == 0`, so `dD == 0`)
    uint256 constant EFROZ_EXP = 1_719_206_563_157_897_575_636_722_995_043_959_640_262_318;
    /// Sum of the per-option wrap-ups `Dtotal = Σ_i (W_i·T_i(end) − D_i)`
    uint256 constant DTOTAL_EXP = 29_816_793_436_842_102_424_363_232_133_130_223_895_145_223;
    /// WP Ch.7: `promoDen = Dtotal + Efroz`
    uint256 constant PROMODEN_EXP = 31_535_999_999_999_999_999_999_955_128_174_183_535_407_541;
    /// WP Ch.7: `promoNum = Pprom + EfrozP` (in this fixture only option 0 has a promoter, so `EfrozP == 0`)
    uint256 constant PROMONUM_EXP = 4_774_819_891_842_251_507_236_151_119_228_587_269_370_893;
    /// The promoter's weight on option 0: `Wr·T_0(end) − Sr + Er`
    uint256 constant PROMOW_EXP = 4_774_819_891_842_251_507_236_151_119_228_587_269_370_893;

    // ── Exact rational values, floored (the WP Ch.1 formula as written, exact `Fraction`s, no floating point) ──
    // The fixed-point recurrence rounds down in each segment, at most 1 wei below the exact value per segment, so a
    // fixed-point value can only be at or below the exact floored value, and short of it by at most the number of
    // segments. In this fixture `G` actually advances over 4 segments (t1/t2/t3/END; at T0, M == 0, so G is frozen
    // and does not advance), option 0 over 3 segments and option 1 over 3 segments; `SEGMENTS` = 5 is an upper
    // bound with margin.
    uint256 constant GX_FLOOR = 81_220_520_377_439_909_366_369;
    uint256 constant TX0_FLOOR = 115_125_495_336_845_028_660_709;
    uint256 constant TX1_FLOOR = 65_091_348_511_448_981_994_604;
    uint256 constant SEGMENTS = 5;

    /// Closed form of the market-wide cumulative weight, `∫max(nf − 1, 0)·SCALE·dt`.
    /// From `T0` to `END` this fixture always has exactly two options holding principal (`nf ≡ 2`), so the closed
    /// form is simply `SCALE·(END − T0)`. This number follows from the whitepaper alone, independent of the
    /// contract's rounding, and is the strongest independent check on `promoDen`.
    uint256 constant I13_INTEGRAL = 31_536_000 * W_SCALE_EXP;

    uint40 START;
    uint40 END;
    uint256 mid;
    uint32 PID;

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

        vm.prank(PROMO);
        admin.registerPromoter();
        PID = admin.promoterId(PROMO);

        START = uint40(T0);
        END = uint40(TEND);
        mid = createMarket(CREATOR, 0, START, END, 3);

        // t = T0: both sides enter at the same moment; T ≡ 0 here, so both keys have entry snapshot 0
        vm.prank(BOB);
        markets.buyIn(mid, 0, BUY_BOB_0, address(0), PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(mid, 1, BUY_CAROL_1, address(0), PayIn.STABLE);

        // t = t1: buy-in with a promoter → Wp, Dp non-zero
        vm.warp(T1);
        vm.prank(DAVE);
        markets.buyIn(mid, 0, BUY_DAVE_0, PROMO, PayIn.STABLE);

        // t = t2: another buy-in with no promoter → from here on D ≠ Dp, and BOB's key has d ≠ 0
        vm.warp(T2);
        vm.prank(BOB);
        markets.buyIn(mid, 0, BUY_BOB_0B, address(0), PayIn.STABLE);

        // t = t3: CAROL exits partly → Efroz non-zero (that part of the WP Ch.7 denominator)
        vm.warp(T3);
        vm.prank(CAROL);
        markets.exit(mid, 1, 0, EXIT_CAROL_1, 0, PayOut(false, false));

        // After expiry, wrap up each of the two used options once (the winning option needs it too)
        vm.warp(TEND);
        markets.finalizeOption(mid, 0);
        markets.finalizeOption(mid, 1);
    }

    // ══════════════ Premises: only show the fixture is not degenerate; they do not catch the defect ══════════════

    /// The fixture's timeline and principal layout are the ones the constants assume. If this test fails, every
    /// expected value below is void.
    function test_premise_fixture_principal_layout_is_what_the_constants_assume() public view {
        assertEq(markets.optionView(mid, 0).W, W0_END_EXP, "premise: option 0 principal at wrap-up");
        assertEq(
            markets.optionView(mid, 1).W,
            BUY_CAROL_1 - EXIT_CAROL_1,
            unicode"premise: option 1 principal at wrap-up = 300e18 − exit amount"
        );
        assertEq(markets.optionView(mid, 2).W, 0, "premise: nobody ever bought option 2");
        assertEq(
            markets.marketView(mid).totalPrincipal,
            W0_END_EXP + BUY_CAROL_1 - EXIT_CAROL_1,
            "premise: M(end) = sum of the two options"
        );
        assertEq(uint256(markets.marketView(mid).usedCount), 2, "premise: exactly two options used");
        assertTrue(markets.marketView(mid).finalizedReady, "premise: both options wrapped up");
    }

    /// `D ≠ Dp`, `d ≠ 0` and `Efroz ≠ 0`: without any one of them, one of the defects above goes unnoticed.
    /// With `D == Dp`, `− o.D` → `− o.Dp` gives the same number;
    /// with `d == 0`, `raw − d` → `raw + d` gives the same number;
    /// with `Efroz == 0`, dropping `+ efroz` gives the same number.
    /// If someone changes the fixture to "same moment, equal amounts, nobody exits", this test fails first, instead
    /// of three checks silently going dead.
    function test_premise_the_three_discriminators_are_live() public view {
        assertTrue(
            markets.optionView(mid, 0).D != markets.optionView(mid, 0).Dp,
            unicode"premise: option 0 has D ≠ Dp (so subtracting Dp instead of D shows)"
        );
        assertTrue(
            markets.positionView(mid, BOB, 0, 0).D != 0,
            unicode"premise: BOB's key has entry-snapshot total d ≠ 0 (so raw + d shows)"
        );
        assertTrue(markets.marketView(mid).efroz != 0, unicode"premise: Efroz ≠ 0 (so dropping + efroz shows)");
    }

    /// The expected constants agree with the exact piecewise rational integral.
    /// `GX_FLOOR / TX0_FLOOR / TX1_FLOOR` were integrated exactly with `fractions.Fraction` from the WP Ch.1,
    /// "1.1 Risk Duration Integral (T_acc)" formula as written, then floored: an algorithm independent of the
    /// fixed-point recurrence. The recurrence rounds `G` and `T` down in each segment, so its values can only fall in
    /// the narrow band `[exact floor − segments, exact floor]`; in this fixture `G` is 1 wei short and both `T` 0 wei.
    /// This test shows the long constants above were not copied back from the implementation.
    function test_premise_constants_match_the_exact_rational_integral() public pure {
        assertLe(G_END_EXP, GX_FLOOR, "fixed-point G must not exceed the exact value (rounding down only lowers it)");
        assertGe(G_END_EXP + SEGMENTS, GX_FLOOR, unicode"fixed-point G is short of the exact value by ≤ segments");
        assertLe(T0_END_EXP, TX0_FLOOR, "fixed-point T_0 must not exceed the exact value");
        assertGe(T0_END_EXP + SEGMENTS, TX0_FLOOR, unicode"T_0 shortfall ≤ segments");
        assertLe(T1_END_EXP, TX1_FLOOR, "fixed-point T_1 must not exceed the exact value");
        assertGe(T1_END_EXP + SEGMENTS, TX1_FLOOR, unicode"T_1 shortfall ≤ segments");
    }

    /// The expected constants agree with each other: the three aggregates can be recomputed from more basic
    /// constants (WP Ch.1, "1.1 Risk Duration Integral (T_acc)"; WP Ch.2; WP Ch.7).
    /// This test uses only constants and never touches the contract (`pure`): a cross-check of the numbers above.
    function test_premise_expected_constants_are_self_consistent() public pure {
        assertEq(GW_EXP, W0_END_EXP * T0_END_EXP - D0_END_EXP, unicode"Gw = W·T − D (WP Ch.2)");
        assertEq(BOB_POSW_EXP, BOB_P_EXP * T0_END_EXP - BOB_D_EXP, unicode"personal weight = P·T − D (WP Ch.1)");
        assertEq(PROMODEN_EXP, DTOTAL_EXP + EFROZ_EXP, "promoDen = Dtotal + Efroz (WP Ch.7)");
        assertEq(BOB_P_EXP, BUY_BOB_0 + BUY_BOB_0B, "BOB's principal is his two buy-ins");
        assertEq(DP0_END_EXP, BUY_DAVE_0 * SNAP_DAVE_EXP, unicode"Dp = the promoted buy-in × its entry snapshot");
        assertEq(
            BOB_D_EXP,
            BUY_BOB_0B * SNAP_BOB2_EXP,
            unicode"BOB's d = second buy-in × its entry snapshot (the first snapshot is 0)"
        );
    }

    /// The expected values are not degenerate: both accumulators actually advance, and the personal weight is not
    /// principal × final value (so the snapshot really is subtracted).
    function test_premise_expected_values_are_not_degenerate() public pure {
        assertTrue(G_END_EXP > 0, "premise: G non-zero");
        assertTrue(T0_END_EXP > 0 && T1_END_EXP > 0, "premise: T non-zero on both options");
        assertTrue(T0_END_EXP != T1_END_EXP, unicode"premise: unequal sides, so the two T must differ (p ≠ 1/2)");
        assertTrue(BOB_D_EXP != 0, "premise: entry-snapshot total non-zero, so the WP Ch.1 subtraction is not a no-op");
        assertTrue(EFROZ_EXP != 0, "premise: frozen exit weight non-zero");
        assertTrue(SNAP_DAVE_EXP != 0 && SNAP_BOB2_EXP != SNAP_DAVE_EXP, "premise: the two snapshots differ, non-zero");
    }

    // ══════════════ Tests that catch the defects: one assertion per test ══════════════

    /// (1) `G(END)` equals `∫SCALE·dt/M` to the wei (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
    ///
    /// Defect caught: with `/ p` changed to `/ (2 * p)` in `MarketAcc.gAt`, this number halves exactly
    /// (`81220520377439909366368` → `40610260188719954683184`).
    /// The expected value was integrated offline segment by segment, not taken from another read path, so two read
    /// paths being wrong together cannot hide the defect.
    function test_at_end_equals_the_offline_integral_of_scale_over_M() public view {
        assertEq(markets.marketView(mid).G, G_END_EXP, unicode"G(end) = Σ_seg ⌊Δt·SCALE/M⌋ (WP Ch.1)");
    }

    /// (2) The winning option's `T_0(END)` equals `∫(1 − p)/W·SCALE·dt` to the wei
    /// (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
    ///
    /// Catches both `dg = 0` (`115125495336845028660709` → `196346015714284938027077`: the `−1/M` term disappears,
    /// which wipes out the effect of `p` entirely) and the halved `G` slope (`→ 155735755525564983343893`).
    function test_winner_option_T_at_end_equals_the_offline_segmented_integral() public view {
        assertEq(markets.optionView(mid, 0).T, T0_END_EXP, unicode"T_0(end) = ∫(1−p₀)/W₀·SCALE·dt (WP Ch.1)");
    }

    /// (3) The losing option's `T_1(END)` also matches to the wei.
    /// Kept apart from (2): if (2) were fooled by only one option being computed wrong, this test still fails;
    /// and option 1 was partly exited midway, so `W_1` changed slope and it goes through different segments from (2).
    function test_loser_option_T_at_end_equals_the_offline_segmented_integral() public view {
        assertEq(markets.optionView(mid, 1).T, T1_END_EXP, unicode"T_1(end) = ∫(1−p₁)/W₁·SCALE·dt (WP Ch.1)");
    }

    /// (4) The entry snapshot is `T` at that moment (entry snapshot: WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
    /// This checks `positionView(...).D == principal × the snapshot computed offline`, not a same-source
    /// "quote == fill" comparison. A halved `G` slope and `dg = 0` both make this number larger
    /// (`981454875…` → `1145030687…` / `1308606500…`).
    function test_entry_snapshot_of_the_promoted_buy_in_equals_the_offline_T_at_that_instant() public view {
        assertEq(
            markets.positionView(mid, DAVE, 0, PID).D,
            BUY_DAVE_0 * SNAP_DAVE_EXP,
            unicode"D of the promoted buy-in = principal × T_0(t1) (WP Ch.1)"
        );
    }

    /// (5) `Gw = W_w·T_w(end) − D_w` subtracts `D`, not `Dp` (WP Ch.2).
    ///
    /// Defect caught: with `− o.D` in `settleInputs.wWeight` changed to `− o.Dp`,
    /// `18100350704781285946594229051101275093829107` → `19165506808947995215665489450267783064353020`
    /// (5.9% too high). The denominators of both the profit split and the $UNRIG split are wrong at once: every winner
    /// gets less, and distributable profit stays in the pool forever. The fixture deliberately makes `D ≠ Dp`
    /// (locked in by the premise test); otherwise the two formulas give the same result and this test would pass
    /// either way.
    function test_settle_inputs_gw_subtracts_D_not_Dp() public view {
        assertEq(markets.settleInputs(mid, 0).wWeight, GW_EXP, unicode"Gw = W_w·T_w(end) − D_w (WP Ch.2)");
    }

    /// (6) Personal profit weight = `P·T(end) − D`: subtract, not add (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
    ///
    /// Defect caught: `raw > d ? raw - d : 0` changed to `raw + d`,
    /// `13325530812939034439358077931872687824458214` → `15455843021272452977500598730205703765506040`.
    /// The `Σ_key posWeight == Gw` check in `ClaimKeys.t.sol` would pass either way: numerator and denominator come
    /// from the same source and move together. This test uses the absolute value computed offline, so a sign flip on
    /// the numerator side shows at once.
    function test_claim_inputs_pos_weight_subtracts_the_entry_snapshot() public view {
        assertEq(
            markets.claimInputs(mid, BOB, uint8(InputKind.POSITION_WIN), 0, 0).posWeight,
            BOB_POSW_EXP,
            unicode"personal profit weight = P·T(end) − D (WP Ch.1)"
        );
    }

    /// (7) The principal behind that weight must also be right (shows that (6) reads the same key, not someone else's
    /// position).
    function test_claim_inputs_pos_principal_is_the_key_own_principal() public view {
        assertEq(
            markets.claimInputs(mid, BOB, uint8(InputKind.POSITION_WIN), 0, 0).posPrincipal,
            BOB_P_EXP,
            "key principal = sum of BOB's two buy-ins"
        );
    }

    /// (8) `promoDen` on the creator path includes `Efroz` (WP Ch.7; the CREATOR branch of `Markets.claimInputs`).
    ///
    /// Defect caught: dropping `+ m.efroz` gives
    /// `31535999999999999999999955128174183535407541` → `29816793436842102424363232133130223895145223`
    /// (5.5% low). The creator's share is cut by too much, the two paths disagree, and part of `Hf` is never claimed.
    function test_creator_promo_den_includes_the_frozen_weight() public view {
        assertEq(
            markets.claimInputs(mid, CREATOR, uint8(InputKind.CREATOR), 0, 0).promoDen,
            PROMODEN_EXP,
            "promoDen on the CREATOR path = Dtotal + Efroz (WP Ch.7)"
        );
    }

    /// (9) `promoDen` on the promoter path also includes `Efroz`, and equals the creator-path value.
    /// Kept apart from (8): each path is one source line, and changing either line must make a test fail.
    function test_referral_promo_den_includes_the_frozen_weight() public view {
        assertEq(
            markets.claimInputs(mid, PROMO, uint8(InputKind.REFERRAL), 0, PID).promoDen,
            PROMODEN_EXP,
            "promoDen on the REFERRAL path = Dtotal + Efroz (WP Ch.7)"
        );
    }

    /// (10) `promoDen` via `marketView` (same WP Ch.7 rule, third read path).
    function test_market_view_promo_den_includes_the_frozen_weight() public view {
        assertEq(markets.marketView(mid).promoDen, PROMODEN_EXP, "marketView.promoDen = Dtotal + Efroz");
    }

    /// (11) `promoDen` via `weightView` (same WP Ch.7 rule, fourth read path).
    function test_weight_view_promo_den_includes_the_frozen_weight() public view {
        assertEq(markets.weightView(mid).promoDen, PROMODEN_EXP, "weightView.promoDen = Dtotal + Efroz");
    }

    /// (12) `promoNum = Pprom + EfrozP` (WP Ch.7). The absolute value on the numerator side, also computed offline.
    function test_promo_num_equals_the_offline_promoted_weight() public view {
        assertEq(markets.marketView(mid).promoNum, PROMONUM_EXP, "promoNum = Pprom + EfrozP (WP Ch.7)");
    }

    /// (13) The promoter's weight on option 0 = `Wr·T_0(end) − Sr + Er` (WP Ch.7).
    function test_referral_weight_equals_the_offline_value() public view {
        assertEq(
            markets.claimInputs(mid, PROMO, uint8(InputKind.REFERRAL), 0, PID).promoWeight,
            PROMOW_EXP,
            unicode"promoter-key weight = Wr·T(end) − Sr + Er (WP Ch.7)"
        );
    }

    /// (14) `promoDen` is within a relative 1e−12 of the whitepaper's closed-form integral.
    ///
    /// From `T0` to `END` this fixture always has exactly two options holding principal, so
    /// `∫max(nf − 1, 0)·SCALE·dt = SCALE·(END − T0) = 3.1536e43`. That number comes from the whitepaper alone,
    /// whatever rounding the contract uses: the strongest independent check in this file.
    /// The relative difference is 1.4e−24 (`Dtotal + Efroz` is 44871825816464592459 wei below the closed form, the
    /// direction coming from `T_i` rounding down per segment), so only the magnitude is asserted here.
    /// Dropping `+ efroz` puts it 5.5% off, a halved `G` slope +50%, `dg = 0` +100%: all far outside the band.
    function test_promo_den_matches_the_whitepaper_integral_within_tolerance() public view {
        uint256 den = markets.marketView(mid).promoDen;
        uint256 diff = den > I13_INTEGRAL ? den - I13_INTEGRAL : I13_INTEGRAL - den;
        assertLe(diff * 1e12, I13_INTEGRAL, unicode"|promoDen − ∫max(nf−1,0)·SCALE·dt| / integral < 1e−12");
    }

    /// (15) `Efroz` is the frozen weight of that one exit (`froz = h·T_i(t3) − dD`).
    /// CAROL's key has `D == 0` (she entered at `T0`, snapshot 0), so `dD == 0` and `froz == h·T_1(t3)`.
    /// This test pins the absolute value of `Efroz` as well, which is what the denominators in (8) to (11) rest on.
    function test_efroz_equals_the_offline_frozen_weight_of_the_exit() public view {
        assertEq(markets.marketView(mid).efroz, EFROZ_EXP, unicode"Efroz = h·T_1(t3) − dD");
    }
}
