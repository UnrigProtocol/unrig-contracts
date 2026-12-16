// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {PayIn, PayOut, InputKind} from "../../src/interfaces/UnrigTypes.sol";

/// Two halves: "stepwise" and "same-block order independence".
///
/// ───── Why this file as well (checked for overlap first) ─────
/// `MarketsAccrual.t.sol` already does the final-value comparison: an exact piecewise rational integral with
/// `fractions.Fraction`, two independent routes giving each other a band of exact values, 15 tests that catch
/// defects. What it does not cover is exactly these two things:
///   · stepwise: it reads the views only at `TEND`; `T` and `G` after the dozen or so entries and exits in between
///     are never checked;
///   · same-block snapshots independent of order: each of its entries and exits is in its own block; several in one
///     block never run.
/// Each half on its own would let a whole class of defects through; the comment on each test below names which one.
///
/// ───── Where the expected values come from (computed from the whitepaper only, never from the implementation) ─────
/// Same approach as `MarketsAccrual.t.sol`, with two independent routes computing each value:
///   (A) the fixed-point recurrence (each segment rounded down on its own): the numbers hard-coded in `_expG()` /
///       `_expT*()` below;
///   (B) an exact piecewise rational integral with `fractions.Fraction` (the WP Ch.1 formula as written):
///       `_exactFloor*()`, giving (A) a band of exact values; see `test_premise_*_match_the_exact_rational_integral`.
/// Neither route calls or reads any contract, and neither copies from the other: (A) is an integer recurrence, (B) a
/// rational integral.
///
/// WP Ch.1, "1.1 Risk Duration Integral (T_acc)": `dT_i/dt = (1 − p_i)/W_i = 1/W_i − 1/M`; `dG/dt = 1/M`
/// WP Ch.1 and WP Ch.2: `t = min(block.timestamp, endTime)`: both accumulators freeze once the market expires
/// Fixed point: `G += ⌊Δt·SCALE/M⌋`; `inc = ⌊Δt·SCALE/W_i⌋`; `T_i += max(inc − (G − GI_i), 0)`
///
/// ───── How to read it ─────
/// "Stepwise" is a single claim: the values match after every step. Splitting 26 steps × 5 quantities into 130
/// `test_` functions would only give 130 copies of boilerplate, and on failure someone would still have to find by
/// hand which step diverged first. Here the tests are split by quantity (`G`, `T_0` … `T_3`, one test each); each test
/// loops along the ladder with the step number in the assertion message: `assertEq` stops at the first mismatch, so
/// what it reports is the earliest step that diverged.
/// The non-degeneracy premises have their own tests, and the premise assertions do not catch the defect on their own.
contract MarketsAccrualStepwiseTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant DAVE = address(0xDA7E);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant TEND = T0 + 365 days;
    uint256 constant NOPT = 4;
    uint256 constant STEPS = 26;

    /// Bound on the gap to route B: `G` actually advances over 10 segments and the four options over 2 / 3 / 2 / 3;
    /// each segment rounds `G` and `inc` down separately, and `T` also inherits the gap on the `G` side, so the
    /// provable bound on `|fixed − exact|` is `segments_G + segments_T`. 16 is that bound with margin.
    /// Measured gap: `G` at most 5 wei below, `T_0` … `T_3` at most 5 / 3 / 4 / 2 wei above.
    uint256 constant BAND = 16;

    uint256 mid;

    /// `G` and the four `T` read from the views after each step (the values synced to `min(now, endTime)`)
    uint256[STEPS] internal snapG;
    uint256[STEPS][NOPT] internal snapT;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        fund(ALICE);
        fund(BOB);
        fund(CAROL);
        fund(DAVE);
        mid = createMarket(CREATOR, 0, uint40(T0), uint40(TEND), uint8(NOPT));

        uint256[STEPS] memory s = _schedule();
        for (uint256 k = 0; k < STEPS; ++k) {
            vm.warp(T0 + s[k]);
            _act(k);
            snapG[k] = markets.marketView(mid).G;
            for (uint256 i = 0; i < NOPT; ++i) {
                snapT[i][k] = markets.optionView(mid, uint8(i)).T;
            }
        }
    }

    /// The actions on the ladder. Every moment is deliberately an odd number of seconds (`+3611`, `+277297`, …)
    /// so that `(t − tG)·SCALE % M == 0` cannot leave the round-downs in `G` and `inc` untested.
    /// All four options are used (`usedCount == 4`), so all four wrap-ups run.
    function _act(uint256 k) private {
        if (k == 0) {
            vm.prank(ALICE);
            markets.buyIn(mid, 0, 137e18 + 7, address(0), PayIn.STABLE);
        } else if (k == 1) {
            vm.prank(BOB);
            markets.buyIn(mid, 1, 411e18 + 13, address(0), PayIn.STABLE);
        } else if (k == 3) {
            vm.prank(CAROL);
            markets.buyIn(mid, 2, 59e18 + 1001, address(0), PayIn.STABLE);
        } else if (k == 5) {
            vm.prank(ALICE);
            markets.buyIn(mid, 0, 23e18 + 3, address(0), PayIn.STABLE);
        } else if (k == 7) {
            vm.prank(BOB);
            markets.exit(mid, 1, 0, 100e18, 0, PayOut(false, false));
        } else if (k == 9) {
            vm.prank(DAVE);
            markets.buyIn(mid, 3, 777e18 + 5, address(0), PayIn.STABLE);
        } else if (k == 11) {
            vm.prank(CAROL);
            markets.exit(mid, 2, 0, 30e18 + 1, 0, PayOut(false, false));
        } else if (k == 13) {
            vm.prank(ALICE);
            markets.buyIn(mid, 1, 250e18 + 9, address(0), PayIn.STABLE);
        } else if (k == 15) {
            vm.prank(CAROL);
            markets.buyIn(mid, 3, 88e18 + 77, address(0), PayIn.STABLE);
        } else if (k == 16) {
            vm.prank(DAVE);
            markets.exit(mid, 3, 0, 400e18, 0, PayOut(false, false));
        } else if (k >= 20 && k <= 23) {
            markets.finalizeOption(mid, uint8(k - 20));
        }
    }

    // ══════════════ Premises: only show the ladder is not degenerate; they do not catch the defect ══════════════

    /// The ladder holds up: all four options were used and wrapped up, and the final principals are the ones the
    /// constants assume. If this test fails, every expected value below is void.
    function test_premise_the_ladder_ran_all_four_options_to_finalization() public view {
        assertEq(uint256(markets.marketView(mid).usedCount), 4, "premise: all four options received buy-ins");
        assertEq(uint256(markets.marketView(mid).finalizedCount), 4, "premise: all four options wrapped up");
        assertEq(markets.optionView(mid, 0).W, 160e18 + 10, "premise: option 0 final principal");
        assertEq(
            markets.optionView(mid, 1).W, 561e18 + 22, "premise: option 1 final principal (net of the 100e18 exit)"
        );
        assertEq(markets.optionView(mid, 2).W, 29e18 + 1000, "premise: option 2 final principal (net of the exit)");
        assertEq(
            markets.optionView(mid, 3).W, 465e18 + 82, "premise: option 3 final principal (net of the 400e18 exit)"
        );
    }

    /// The ladder is not a flat line: `G` rises strictly at every step while the market holds money, and `T_0` moves
    /// at least three times. Without this, many of the 26 stepwise rows could be the same number repeated, which
    /// would amount to testing only the end value.
    function test_premise_the_ladder_actually_moves_at_every_live_step() public pure {
        uint256[STEPS] memory g = _expG();
        // Before step 0, M == 0 and G is frozen (it does not advance while M == 0); from step 1 it rises strictly
        // until expiry
        for (uint256 k = 2; k <= 19; ++k) {
            assertTrue(g[k] > g[k - 1], "premise: G rises strictly at each step while the market holds money");
        }
        uint256 moved;
        uint256[STEPS] memory t0 = _expT0();
        for (uint256 k = 1; k < 20; ++k) {
            if (t0[k] != t0[k - 1]) ++moved;
        }
        assertGe(moved, 3, "premise: T_0 moves at least three times on the ladder");
    }

    /// Route A's constants fall inside route B's band.
    /// `_exactFloorG()` was integrated exactly with `fractions.Fraction` from the WP Ch.1,
    /// "1.1 Risk Duration Integral (T_acc)" formula as written, then floored: an algorithm independent of the
    /// fixed-point recurrence. This test shows the 26 numbers above were not copied back from the implementation.
    function test_premise_G_constants_match_the_exact_rational_integral() public pure {
        uint256[STEPS] memory a = _expG();
        uint256[STEPS] memory b = _exactFloorG();
        for (uint256 k = 0; k < STEPS; ++k) {
            assertLe(a[k], b[k] + BAND, string.concat("G gap upper bound, step ", _u(k)));
            assertGe(a[k] + BAND, b[k], string.concat("G gap lower bound, step ", _u(k)));
        }
    }

    /// The constants of the four `T` likewise fall inside the band of the exact piecewise integral (the WP Ch.1
    /// formula as written).
    function test_premise_T_constants_match_the_exact_rational_integral() public pure {
        for (uint256 i = 0; i < NOPT; ++i) {
            uint256[STEPS] memory a = _expTof(i);
            uint256[STEPS] memory b = _exactFloorTof(i);
            for (uint256 k = 0; k < STEPS; ++k) {
                assertLe(a[k], b[k] + BAND, string.concat("T gap upper bound opt", _u(i), " step ", _u(k)));
                assertGe(a[k] + BAND, b[k], string.concat("T gap lower bound opt", _u(i), " step ", _u(k)));
            }
        }
    }

    // ══════════════ Tests that catch the defects ══════════════

    /// (1) `G` equals the offline integral to the wei after every step of the ladder
    /// (WP Ch.1, "1.1 Risk Duration Integral (T_acc)"; stepwise).
    ///
    /// The class of defect that the final-value comparison lets through and only the stepwise check catches: diverging
    /// midway and converging again by expiry. A typical case is the view-side `_gNow` writing
    /// `t = _clamp(m.endTime)` as `t = uint40(block.timestamp)`: the two are equal at the moment of expiry, so
    /// `MarketsAccrual.t.sol`, which reads the views only at `TEND`, passes; here steps 24 and 25 (1 second and
    /// 33 days after expiry) show it at once (WP Ch.1 and WP Ch.2: accumulation freezes at expiry).
    /// `assertEq` stops at the first mismatch, so it reports the earliest step that diverged.
    function test_stepwise_G_matches_the_offline_recursion_at_every_step() public view {
        uint256[STEPS] memory e = _expG();
        for (uint256 k = 0; k < STEPS; ++k) {
            assertEq(snapG[k], e[k], string.concat("G diverges at step ", _u(k), " (WP Ch.1)"));
        }
    }

    /// (2) `T_0` matches step by step (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
    /// Option 0 only ever receives buy-ins and no exits: the cleanest slope of the four.
    function test_stepwise_option0_T_matches_the_offline_recursion_at_every_step() public view {
        _stepwiseT(0);
    }

    /// (3) `T_1` matches step by step. Option 1 is partly exited midway (step 7) and topped up again (step 13):
    /// `W_1` changes slope twice, so its segments are entirely different from (2).
    function test_stepwise_option1_T_matches_the_offline_recursion_at_every_step() public view {
        _stepwiseT(1);
    }

    /// (4) `T_2` matches step by step. Option 2 has the smallest principal: `1/W_2` is the largest, so the
    /// subtracted term takes the smallest share of `inc − ΔG`; it and (5) are the two extremes.
    function test_stepwise_option2_T_matches_the_offline_recursion_at_every_step() public view {
        _stepwiseT(2);
    }

    /// (5) `T_3` matches step by step. Option 3 is entered last (step 9): before that `W_3 == 0`, and in that case
    /// `_syncOption` only moves `tI` and `GI` and leaves `T` alone; only this test goes down that path.
    function test_stepwise_option3_T_matches_the_offline_recursion_at_every_step() public view {
        _stepwiseT(3);
    }

    function _stepwiseT(uint256 i) private view {
        uint256[STEPS] memory e = _expTof(i);
        for (uint256 k = 0; k < STEPS; ++k) {
            assertEq(snapT[i][k], e[k], string.concat("T_", _u(i), " diverges at step ", _u(k), " (WP Ch.1)"));
        }
    }

    /// (6) After expiry both accumulators are frozen and still read the offline value at the moment of expiry
    /// (WP Ch.1 and WP Ch.2).
    ///
    /// Kept apart from (1) to (5): if the ladder is ever shortened, this claim must still stand on its own.
    /// It compares against the offline constant for step 19 (the moment of expiry), not a same-source
    /// "step 25 == step 19" check: with both sides from the same source, a wrong freeze point makes both wrong
    /// together.
    function test_accumulators_stay_frozen_after_endTime() public view {
        assertEq(
            snapG[25], _expG()[19], "G 33 days after expiry equals the offline value at expiry (WP Ch.1 / WP Ch.2)"
        );
    }

    /// (7) The freeze holds for every option's `T` as well. Kept apart from (6): `G` and `T` are separate code.
    function test_option_T_stays_frozen_after_endTime() public view {
        for (uint256 i = 0; i < NOPT; ++i) {
            assertEq(
                snapT[i][25],
                _expTof(i)[19],
                string.concat("after expiry T_", _u(i), " still equals the offline value at expiry (WP Ch.1 / WP Ch.2)")
            );
        }
    }

    function _expTof(uint256 i) private pure returns (uint256[STEPS] memory) {
        if (i == 0) return _expT0();
        if (i == 1) return _expT1();
        if (i == 2) return _expT2();
        return _expT3();
    }

    function _exactFloorTof(uint256 i) private pure returns (uint256[STEPS] memory) {
        if (i == 0) return _exactFloorT0();
        if (i == 1) return _exactFloorT1();
        if (i == 2) return _exactFloorT2();
        return _exactFloorT3();
    }

    // ══════════════ Offline constants ══════════════

    // Moments (seconds after T0)
    function _schedule() private pure returns (uint256[26] memory s) {
        s[0] = 0;
        s[1] = 3_611;
        s[2] = 44_107;
        s[3] = 277_297;
        s[4] = 778_834;
        s[5] = 1_468_853;
        s[6] = 2_433_605;
        s[7] = 3_549_607;
        s[8] = 4_752_061;
        s[9] = 7_635_661;
        s[10] = 8_902_531;
        s[11] = 12_096_013;
        s[12] = 14_367_602;
        s[13] = 17_391_629;
        s[14] = 20_132_199;
        s[15] = 23_346_041;
        s[16] = 25_930_805;
        s[17] = 28_598_417;
        s[18] = 31_532_459;
        s[19] = 31_536_000;
        s[20] = 31_536_000;
        s[21] = 31_536_000;
        s[22] = 31_536_000;
        s[23] = 31_536_000;
        s[24] = 31_536_001;
        s[25] = 34_391_767;
    }

    /// Expected `G` after each step (route A: fixed-point recurrence, computed offline)
    function _expG() private pure returns (uint256[26] memory e) {
        e[0] = 0;
        e[1] = 26_357_664_233_576_642_334;
        e[2] = 100_255_474_452_554_744_521;
        e[3] = 525_784_671_532_846_715_308;
        e[4] = 1_352_040_025_733_835_181_792;
        e[5] = 2_488_809_383_229_716_563_735;
        e[6] = 4_020_161_764_182_097_513_626;
        e[7] = 5_791_593_510_213_843_542_493;
        e[8] = 8_060_374_642_289_315_236_222;
        e[9] = 13_501_129_359_270_447_301_182;
        e[10] = 14_470_425_457_204_647_759_485;
        e[11] = 16_913_793_475_567_310_343_636;
        e[12] = 18_692_641_557_008_187_397_803;
        e[13] = 21_060_712_817_775_611_045_074;
        e[14] = 22_855_454_140_630_882_818_576;
        e[15] = 24_960_131_285_359_108_095_471;
        e[16] = 26_560_604_350_374_587_970_528;
        e[17] = 28_756_169_782_473_353_400_613;
        e[18] = 31_171_019_165_189_402_781_115;
        e[19] = 31_173_933_568_481_583_851_071;
        e[20] = 31_173_933_568_481_583_851_071;
        e[21] = 31_173_933_568_481_583_851_071;
        e[22] = 31_173_933_568_481_583_851_071;
        e[23] = 31_173_933_568_481_583_851_071;
        e[24] = 31_173_933_568_481_583_851_071;
        e[25] = 31_173_933_568_481_583_851_071;
    }

    /// Expected `T_0` after each step (route A)
    function _expT0() private pure returns (uint256[26] memory e) {
        e[0] = 0;
        e[1] = 0;
        e[2] = 221_693_430_656_934_306_557;
        e[3] = 1_498_281_021_897_810_218_895;
        e[4] = 4_332_879_682_295_361_898_209;
        e[5] = 8_232_745_361_295_830_880_972;
        e[6] = 12_731_092_980_343_449_930_704;
        e[7] = 17_934_673_734_311_703_901_401;
        e[8] = 23_181_230_102_236_232_207_202;
        e[9] = 35_762_975_385_255_100_141_116;
        e[10] = 42_711_616_787_320_899_682_318;
        e[11] = 60_227_511_268_958_237_096_919;
        e[12] = 72_646_094_437_517_360_041_865;
        e[13] = 89_178_191_926_749_936_393_413;
        e[14] = 104_512_013_103_894_664_618_840;
        e[15] = 122_493_848_459_166_439_340_690;
        e[16] = 137_048_150_394_150_959_464_623;
        e[17] = 151_525_159_962_052_194_033_496;
        e[18] = 167_448_073_079_336_144_651_848;
        e[19] = 167_467_289_926_043_963_581_891;
        e[20] = 167_467_289_926_043_963_581_891;
        e[21] = 167_467_289_926_043_963_581_891;
        e[22] = 167_467_289_926_043_963_581_891;
        e[23] = 167_467_289_926_043_963_581_891;
        e[24] = 167_467_289_926_043_963_581_891;
        e[25] = 167_467_289_926_043_963_581_891;
    }

    /// Expected `T_1` after each step (route A)
    function _expT1() private pure returns (uint256[26] memory e) {
        e[0] = 0;
        e[1] = 0;
        e[2] = 24_632_603_406_326_034_062;
        e[3] = 166_475_669_099_756_690_995;
        e[4] = 560_504_986_431_614_939_801;
        e[5] = 1_102_613_974_434_517_012_792;
        e[6] = 1_918_590_060_635_420_734_360;
        e[7] = 2_862_491_647_937_008_038_740;
        e[8] = 4_460_122_091_424_237_309_479;
        e[9] = 8_291_393_097_915_774_054_421;
        e[10] = 11_395_633_977_473_535_010_739;
        e[11] = 19_220_696_827_278_074_998_506;
        e[12] = 24_745_993_440_370_960_001_911;
        e[13] = 32_101_481_665_134_082_978_028;
        e[14] = 35_191_891_857_430_326_355_849;
        e[15] = 38_815_988_331_240_425_499_407;
        e[16] = 41_822_937_726_117_993_752_511;
        e[17] = 44_382_473_898_297_303_188_550;
        e[18] = 47_197_645_905_955_585_358_645;
        e[19] = 47_201_043_445_622_406_071_220;
        e[20] = 47_201_043_445_622_406_071_220;
        e[21] = 47_201_043_445_622_406_071_220;
        e[22] = 47_201_043_445_622_406_071_220;
        e[23] = 47_201_043_445_622_406_071_220;
        e[24] = 47_201_043_445_622_406_071_220;
        e[25] = 47_201_043_445_622_406_071_220;
    }

    /// Expected `T_2` after each step (route A)
    function _expT2() private pure returns (uint256[26] memory e) {
        e[0] = 0;
        e[1] = 0;
        e[2] = 0;
        e[3] = 0;
        e[4] = 7_674_371_764_443_079_185_903;
        e[5] = 18_232_839_695_082_790_825_877;
        e[6] = 33_053_216_127_689_731_632_459;
        e[7] = 50_197_072_517_251_205_621_656;
        e[8] = 68_308_867_656_362_174_260_114;
        e[9] = 111_742_689_210_567_482_043_909;
        e[10] = 132_245_765_993_989_213_424_694;
        e[11] = 183_929_211_534_948_583_820_527;
        e[12] = 260_481_018_625_921_497_168_751;
        e[13] = 362_389_740_468_602_345_787_797;
        e[14] = 455_097_412_938_850_519_031_453;
        e[15] = 563_814_873_725_156_772_691_726;
        e[16] = 651_344_193_763_589_565_605_297;
        e[17] = 741_135_249_021_145_969_417_052;
        e[18] = 839_894_261_707_395_433_789_176;
        e[19] = 840_013_450_752_379_114_783_975;
        e[20] = 840_013_450_752_379_114_783_975;
        e[21] = 840_013_450_752_379_114_783_975;
        e[22] = 840_013_450_752_379_114_783_975;
        e[23] = 840_013_450_752_379_114_783_975;
        e[24] = 840_013_450_752_379_114_783_975;
        e[25] = 840_013_450_752_379_114_783_975;
    }

    /// Expected `T_3` after each step (route A)
    function _expT3() private pure returns (uint256[26] memory e) {
        e[0] = 0;
        e[1] = 0;
        e[2] = 0;
        e[3] = 0;
        e[4] = 0;
        e[5] = 0;
        e[6] = 0;
        e[7] = 0;
        e[8] = 0;
        e[9] = 0;
        e[10] = 661_167_222_529_120_005_006;
        e[11] = 2_327_814_648_181_901_436_273;
        e[12] = 3_472_504_533_278_990_920_054;
        e[13] = 4_996_359_913_438_208_199_399;
        e[14] = 6_728_735_707_700_053_542_991;
        e[15] = 8_760_277_353_190_618_484_860;
        e[16] = 10_147_970_762_163_577_915_878;
        e[17] = 13_689_205_330_064_812_484_781;
        e[18] = 17_584_123_689_284_246_974_134;
        e[19] = 17_588_824_339_755_506_764_392;
        e[20] = 17_588_824_339_755_506_764_392;
        e[21] = 17_588_824_339_755_506_764_392;
        e[22] = 17_588_824_339_755_506_764_392;
        e[23] = 17_588_824_339_755_506_764_392;
        e[24] = 17_588_824_339_755_506_764_392;
        e[25] = 17_588_824_339_755_506_764_392;
    }

    /// Route B: exact piecewise integral with `fractions.Fraction`, floored (the WP Ch.1 formula as written)
    function _exactFloorG() private pure returns (uint256[26] memory e) {
        e[0] = 0;
        e[1] = 26_357_664_233_576_642_334;
        e[2] = 100_255_474_452_554_744_521;
        e[3] = 525_784_671_532_846_715_308;
        e[4] = 1_352_040_025_733_835_181_793;
        e[5] = 2_488_809_383_229_716_563_736;
        e[6] = 4_020_161_764_182_097_513_628;
        e[7] = 5_791_593_510_213_843_542_495;
        e[8] = 8_060_374_642_289_315_236_225;
        e[9] = 13_501_129_359_270_447_301_184;
        e[10] = 14_470_425_457_204_647_759_488;
        e[11] = 16_913_793_475_567_310_343_639;
        e[12] = 18_692_641_557_008_187_397_806;
        e[13] = 21_060_712_817_775_611_045_078;
        e[14] = 22_855_454_140_630_882_818_581;
        e[15] = 24_960_131_285_359_108_095_475;
        e[16] = 26_560_604_350_374_587_970_532;
        e[17] = 28_756_169_782_473_353_400_618;
        e[18] = 31_171_019_165_189_402_781_119;
        e[19] = 31_173_933_568_481_583_851_076;
        e[20] = 31_173_933_568_481_583_851_076;
        e[21] = 31_173_933_568_481_583_851_076;
        e[22] = 31_173_933_568_481_583_851_076;
        e[23] = 31_173_933_568_481_583_851_076;
        e[24] = 31_173_933_568_481_583_851_076;
        e[25] = 31_173_933_568_481_583_851_076;
    }

    function _exactFloorT0() private pure returns (uint256[26] memory e) {
        e[0] = 0;
        e[1] = 0;
        e[2] = 221_693_430_656_934_306_556;
        e[3] = 1_498_281_021_897_810_218_894;
        e[4] = 4_332_879_682_295_361_898_207;
        e[5] = 8_232_745_361_295_830_880_970;
        e[6] = 12_731_092_980_343_449_930_702;
        e[7] = 17_934_673_734_311_703_901_399;
        e[8] = 23_181_230_102_236_232_207_199;
        e[9] = 35_762_975_385_255_100_141_113;
        e[10] = 42_711_616_787_320_899_682_315;
        e[11] = 60_227_511_268_958_237_096_916;
        e[12] = 72_646_094_437_517_360_041_862;
        e[13] = 89_178_191_926_749_936_393_409;
        e[14] = 104_512_013_103_894_664_618_836;
        e[15] = 122_493_848_459_166_439_340_686;
        e[16] = 137_048_150_394_150_959_464_619;
        e[17] = 151_525_159_962_052_194_033_492;
        e[18] = 167_448_073_079_336_144_651_844;
        e[19] = 167_467_289_926_043_963_581_886;
        e[20] = 167_467_289_926_043_963_581_886;
        e[21] = 167_467_289_926_043_963_581_886;
        e[22] = 167_467_289_926_043_963_581_886;
        e[23] = 167_467_289_926_043_963_581_886;
        e[24] = 167_467_289_926_043_963_581_886;
        e[25] = 167_467_289_926_043_963_581_886;
    }

    function _exactFloorT1() private pure returns (uint256[26] memory e) {
        e[0] = 0;
        e[1] = 0;
        e[2] = 24_632_603_406_326_034_062;
        e[3] = 166_475_669_099_756_690_994;
        e[4] = 560_504_986_431_614_939_799;
        e[5] = 1_102_613_974_434_517_012_791;
        e[6] = 1_918_590_060_635_420_734_358;
        e[7] = 2_862_491_647_937_008_038_738;
        e[8] = 4_460_122_091_424_237_309_477;
        e[9] = 8_291_393_097_915_774_054_419;
        e[10] = 11_395_633_977_473_535_010_737;
        e[11] = 19_220_696_827_278_074_998_503;
        e[12] = 24_745_993_440_370_960_001_909;
        e[13] = 32_101_481_665_134_082_978_025;
        e[14] = 35_191_891_857_430_326_355_846;
        e[15] = 38_815_988_331_240_425_499_404;
        e[16] = 41_822_937_726_117_993_752_509;
        e[17] = 44_382_473_898_297_303_188_547;
        e[18] = 47_197_645_905_955_585_358_642;
        e[19] = 47_201_043_445_622_406_071_217;
        e[20] = 47_201_043_445_622_406_071_217;
        e[21] = 47_201_043_445_622_406_071_217;
        e[22] = 47_201_043_445_622_406_071_217;
        e[23] = 47_201_043_445_622_406_071_217;
        e[24] = 47_201_043_445_622_406_071_217;
        e[25] = 47_201_043_445_622_406_071_217;
    }

    function _exactFloorT2() private pure returns (uint256[26] memory e) {
        e[0] = 0;
        e[1] = 0;
        e[2] = 0;
        e[3] = 0;
        e[4] = 7_674_371_764_443_079_185_902;
        e[5] = 18_232_839_695_082_790_825_876;
        e[6] = 33_053_216_127_689_731_632_457;
        e[7] = 50_197_072_517_251_205_621_655;
        e[8] = 68_308_867_656_362_174_260_112;
        e[9] = 111_742_689_210_567_482_043_907;
        e[10] = 132_245_765_993_989_213_424_691;
        e[11] = 183_929_211_534_948_583_820_524;
        e[12] = 260_481_018_625_921_497_168_748;
        e[13] = 362_389_740_468_602_345_787_794;
        e[14] = 455_097_412_938_850_519_031_449;
        e[15] = 563_814_873_725_156_772_691_723;
        e[16] = 651_344_193_763_589_565_605_294;
        e[17] = 741_135_249_021_145_969_417_049;
        e[18] = 839_894_261_707_395_433_789_172;
        e[19] = 840_013_450_752_379_114_783_971;
        e[20] = 840_013_450_752_379_114_783_971;
        e[21] = 840_013_450_752_379_114_783_971;
        e[22] = 840_013_450_752_379_114_783_971;
        e[23] = 840_013_450_752_379_114_783_971;
        e[24] = 840_013_450_752_379_114_783_971;
        e[25] = 840_013_450_752_379_114_783_971;
    }

    function _exactFloorT3() private pure returns (uint256[26] memory e) {
        e[0] = 0;
        e[1] = 0;
        e[2] = 0;
        e[3] = 0;
        e[4] = 0;
        e[5] = 0;
        e[6] = 0;
        e[7] = 0;
        e[8] = 0;
        e[9] = 0;
        e[10] = 661_167_222_529_120_005_006;
        e[11] = 2_327_814_648_181_901_436_272;
        e[12] = 3_472_504_533_278_990_920_053;
        e[13] = 4_996_359_913_438_208_199_397;
        e[14] = 6_728_735_707_700_053_542_989;
        e[15] = 8_760_277_353_190_618_484_858;
        e[16] = 10_147_970_762_163_577_915_876;
        e[17] = 13_689_205_330_064_812_484_779;
        e[18] = 17_584_123_689_284_246_974_132;
        e[19] = 17_588_824_339_755_506_764_390;
        e[20] = 17_588_824_339_755_506_764_390;
        e[21] = 17_588_824_339_755_506_764_390;
        e[22] = 17_588_824_339_755_506_764_390;
        e[23] = 17_588_824_339_755_506_764_390;
        e[24] = 17_588_824_339_755_506_764_390;
        e[25] = 17_588_824_339_755_506_764_390;
    }
}

/// The other half: several entries and exits in one block; after reordering, `T` / `G` / each user's weight are
/// identical to the wei.
///
/// ───── Why this holds, and why it is not self-evident ─────
/// Both accumulators "sync to `t` first, then write this call". Within one block `t == tG == tI`,
/// so the first call in the block advances both accumulators to `t`, and for the later calls `_gAt` / `_tAt` return
/// the value unchanged because neither `t > tG` nor `t > tI` holds. So as long as syncing strictly precedes writing,
/// the order within a block does not matter.
/// Move any write ahead of the sync (e.g. `m.totalPrincipal += amount` before `_syncGlobal` in `_buyInWrite`) and
/// this breaks at once: the first call in the block integrates the previous segment with an M that already includes
/// its own principal, and which call comes first is exactly what the order decides.
///
/// ───── Two kinds of check together ─────
/// Asserting only "market X == market Y" is a same-source comparison: if the formula itself is wrong, both sides are
/// wrong together and still equal to the wei. So every quantity in this contract has two tests:
///   · one "unchanged by reordering" (`X == Y`), which covers only the ordering claim;
///   · one "absolute value == offline constant" (`X == constant`), with the constants computed offline from
///     WP Ch.1, "1.1 Risk Duration Integral (T_acc)" using the same algorithm as `MarketsAccrualStepwiseTest`, and
///     checked against the band from the second, independent route.
///
/// ───── Quantities that are not expected to match (listed so nobody adds assertions for them later) ─────
/// The exit penalty follows `B·ln(M/(M−h))` (WP Ch.1, "1.2 Early Exit and Penalty Pricing"), where `B = M − W` and `M`
/// are the values already written within this block, so `penaltyPool`, `net` and `um[mid][user]` depend on order by
/// nature. What does not depend on order is `W`, `D`, `T`, `G`, `efroz` and the two sets of weights computed from
/// them.
contract MarketsAccrualOrderTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant ALICE = address(0xA11CE);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant DAVE = address(0xDA7E);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant TEND = T0 + 200 days;
    /// The same-block moment: deliberately an odd number of seconds
    uint256 constant TB = T0 + 77 days + 5 hours + 313;
    uint256 constant NOPT = 3;

    // ── Offline constants (route A = fixed-point recurrence) ──
    uint256 constant G_END_EXP = 35_128_020_760_869_565_216_390;
    uint256 constant T0_END_EXP = 93_988_326_886_189_258_307_948;
    uint256 constant T1_END_EXP = 20_788_028_921_670_117_323_389;
    uint256 constant T2_END_EXP = 99_426_283_961_352_656_983_399;
    // ── Route B: exact piecewise integral with `fractions.Fraction`, floored (the WP Ch.1 formula as written) ──
    uint256 constant GX_FLOOR = 35_128_020_760_869_565_216_390;
    uint256 constant TX0_FLOOR = 93_988_326_886_189_258_307_949;
    uint256 constant TX1_FLOOR = 20_788_028_921_670_117_323_390;
    uint256 constant TX2_FLOOR = 99_426_283_961_352_656_983_399;
    /// `G` actually advances over 2 segments and the three options over 2 / 2 / 1; the bound of 8 has margin.
    /// Measured gap: `G` 0 wei, `T` 1 / 1 / 0 wei.
    uint256 constant BAND = 8;

    // ── Per-user weights `P·T(end) − D` (WP Ch.1, "1.1 Risk Duration Integral (T_acc)") ──
    uint256 constant PW_ALICE_EXP = 9_398_832_688_618_925_830_888_788_326_886_189_258_307_948;
    uint256 constant PW_BOB_EXP = 5_404_887_519_634_230_503_748_531_537_253_278_122_825_776;
    uint256 constant PW_CAROL_EXP = 3_076_848_557_033_248_082_074_934_773_248_081_841_392_939;
    uint256 constant PW_DAVE_EXP = 837_582_244_858_523_119_654_133_985_148_378_191_871_456;
    uint256 constant PW_ALICE2_EXP = 8_948_365_556_521_739_130_196_156_827_342_995_168_717_783;

    /// Market run in forward order, and market run in reverse order
    uint256 fwd;
    uint256 rev;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        fund(ALICE);
        fund(BOB);
        fund(CAROL);
        fund(DAVE);
        fwd = createMarket(CREATOR, 0, uint40(T0), uint40(TEND), uint8(NOPT));
        rev = createMarket(CREATOR, 0, uint40(T0), uint40(TEND), uint8(NOPT));

        // Warm-up: identical in both markets, not part of the reordering
        _warm(fwd);
        _warm(rev);

        // Four entries/exits in the same block. Time does not move after `vm.warp`: all four share one
        // `block.timestamp`
        vm.warp(TB);
        _op(fwd, 0);
        _op(fwd, 1);
        _op(fwd, 2);
        _op(fwd, 3);
        _op(rev, 3);
        _op(rev, 2);
        _op(rev, 1);
        _op(rev, 0);

        vm.warp(TEND);
        for (uint256 i = 0; i < NOPT; ++i) {
            markets.finalizeOption(fwd, uint8(i));
            markets.finalizeOption(rev, uint8(i));
        }
    }

    function _warm(uint256 m) private {
        vm.prank(ALICE);
        markets.buyIn(m, 0, 100e18 + 1, address(0), PayIn.STABLE);
        vm.prank(BOB);
        markets.buyIn(m, 1, 300e18 + 3, address(0), PayIn.STABLE);
    }

    /// The four same-block calls: three buy-ins and one exit, across three different options.
    /// Call 3 (BOB exits option 1) and call 1 (DAVE buys into option 1) are on the same option, so after reordering
    /// `W_1` at the moment of the exit really differs (around 355e18 in forward order, 300e18 in reverse), and so does
    /// the penalty, while `T_1`, `D_1` and `efroz` must match exactly: that is what lets this claim catch an
    /// order-dependence defect.
    function _op(uint256 m, uint256 j) private {
        if (j == 0) {
            vm.prank(CAROL);
            markets.buyIn(m, 0, 70e18 + 11, address(0), PayIn.STABLE);
        } else if (j == 1) {
            vm.prank(DAVE);
            markets.buyIn(m, 1, 55e18 + 13, address(0), PayIn.STABLE);
        } else if (j == 2) {
            vm.prank(ALICE);
            markets.buyIn(m, 2, 90e18 + 17, address(0), PayIn.STABLE);
        } else {
            vm.prank(BOB);
            markets.exit(m, 1, 0, 40e18 + 19, 0, PayOut(false, false));
        }
    }

    // ══════════════ Premises: these do not catch the defect ══════════════

    /// The fixture really sets up "a buy-in and an exit on the same option within one block", and the penalty really
    /// differs with the order (WP Ch.1, "1.2 Early Exit and Penalty Pricing"): evidence that the claim is non-trivial,
    /// not "everything is the same anyway".
    /// If someone later moves these four calls into separate blocks, or onto three unrelated options, this test fails
    /// first.
    function test_premise_the_reordering_is_observable_at_all() public view {
        assertTrue(
            markets.marketView(fwd).penaltyPool != markets.marketView(rev).penaltyPool,
            "premise: the contract sees the reordering (the penalty uses M and W as already written in this block)"
        );
        assertTrue(markets.marketView(fwd).efroz != 0, "premise: the exit in the block really froze weight");
        assertEq(uint256(markets.marketView(fwd).usedCount), 3, "premise: all three options used");
        assertTrue(markets.marketView(fwd).finalizedReady, "premise: forward-order market fully wrapped up");
        assertTrue(markets.marketView(rev).finalizedReady, "premise: reverse-order market fully wrapped up");
    }

    /// Route A's constants fall inside the band of route B (exact piecewise integral with `fractions.Fraction`).
    function test_premise_constants_match_the_exact_rational_integral() public pure {
        assertLe(G_END_EXP, GX_FLOOR + BAND, "G gap upper bound");
        assertGe(G_END_EXP + BAND, GX_FLOOR, "G gap lower bound");
        assertLe(T0_END_EXP, TX0_FLOOR + BAND, "T_0 gap upper bound");
        assertGe(T0_END_EXP + BAND, TX0_FLOOR, "T_0 gap lower bound");
        assertLe(T1_END_EXP, TX1_FLOOR + BAND, "T_1 gap upper bound");
        assertGe(T1_END_EXP + BAND, TX1_FLOOR, "T_1 gap lower bound");
        assertLe(T2_END_EXP, TX2_FLOOR + BAND, "T_2 gap upper bound");
        assertGe(T2_END_EXP + BAND, TX2_FLOOR, "T_2 gap lower bound");
    }

    /// The expected constants agree with each other: ALICE's option-2 weight can be recomputed from more basic
    /// constants (WP Ch.1, "1.1 Risk Duration Integral (T_acc)"), and weights that should differ do. Uses only
    /// constants and never touches the contract.
    function test_premise_expected_constants_are_self_consistent() public pure {
        // ALICE's buy-in is the first on option 2: before it W_2 == 0, so `_syncOption` only moves tI and GI and leaves
        // T alone; hence entry snapshot T_2(TB) == 0, `pos.D == 0`, and the weight is exactly P·T_2(end) (the
        // subtracted term of WP Ch.1 is zero)
        assertEq(
            PW_ALICE2_EXP, (90e18 + 17) * T2_END_EXP, unicode"option 2 first buy-in: weight = P·T (entry snapshot 0)"
        );
        assertTrue(PW_ALICE_EXP != PW_CAROL_EXP, "two users on the same option have different weights (entry times)");
        assertTrue(PW_BOB_EXP != PW_DAVE_EXP, "the two users on option 1 have different weights");
    }

    // ══════════════ Tests that catch the defects ══════════════

    /// (1) After reordering, `G` is identical to the wei (same-block snapshots do not depend on order).
    /// Moving `m.totalPrincipal += amount` ahead of `_syncGlobal` in `_buyInWrite` makes this test fail at once: in
    /// forward order the first call is CAROL's 70e18, in reverse order BOB's exit, so the `M` each side uses to
    /// integrate the previous segment differs.
    function test_same_block_reordering_leaves_G_identical() public view {
        assertEq(markets.marketView(fwd).G, markets.marketView(rev).G, "G must match to the wei after reordering");
    }

    /// (2) After reordering, every option's `T` is identical to the wei.
    /// Kept apart from (1): `G` and `T` are separate code; moving the `o.W += amount` write in `_buyInWrite` ahead of
    /// `_syncOption` fails only this test, not (1).
    function test_same_block_reordering_leaves_every_option_T_identical() public view {
        for (uint256 i = 0; i < NOPT; ++i) {
            assertEq(
                markets.optionView(fwd, uint8(i)).T,
                markets.optionView(rev, uint8(i)).T,
                string.concat("T_", _u(i), " must be identical to the wei after reordering")
            );
        }
    }

    /// (3) After reordering, every option's `D` (sum of principal × entry snapshot) is identical to the wei.
    /// `D` is the other half of the WP Ch.1 subtracted term (principal × entry snapshot): with `T` right and `D` wrong,
    /// the money is still split wrong.
    function test_same_block_reordering_leaves_every_option_D_identical() public view {
        for (uint256 i = 0; i < NOPT; ++i) {
            assertEq(
                markets.optionView(fwd, uint8(i)).D,
                markets.optionView(rev, uint8(i)).D,
                string.concat("D_", _u(i), " must be identical to the wei after reordering")
            );
        }
    }

    /// (4) After reordering, the frozen weight `Efroz` of that exit is identical to the wei.
    /// `froz = h·T_i − dD`: `T_i` is the value after syncing, so it must not see which call in the block came first.
    function test_same_block_reordering_leaves_efroz_identical() public view {
        assertEq(
            markets.marketView(fwd).efroz, markets.marketView(rev).efroz, "Efroz must match to the wei after reordering"
        );
    }

    /// (5) After reordering, the allocation weights of the five position keys are identical to the wei
    /// (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
    /// These are the per-user weights. If the first four quantities are right and this test fails, the error is on the
    /// `pos.D` side.
    function test_same_block_reordering_leaves_every_position_weight_identical() public view {
        assertEq(_pw(fwd, ALICE, 0), _pw(rev, ALICE, 0), "ALICE option 0");
        assertEq(_pw(fwd, BOB, 1), _pw(rev, BOB, 1), "BOB option 1 (partly exited in the block)");
        assertEq(_pw(fwd, CAROL, 0), _pw(rev, CAROL, 0), "CAROL option 0 (bought in within the block)");
        assertEq(_pw(fwd, DAVE, 1), _pw(rev, DAVE, 1), "DAVE option 1 (bought in within the block)");
        assertEq(_pw(fwd, ALICE, 2), _pw(rev, ALICE, 2), "ALICE option 2 (bought in within the block, first on it)");
    }

    /// (6) The forward-order market's `G` equals the absolute value of the offline integral (`G` is derived from
    /// WP Ch.1, "1.1 Risk Duration Integral (T_acc)", which itself only defines M).
    /// (1) to (5) are all same-source `X == Y` comparisons: if the formula itself is wrong they are wrong together and
    /// still equal to the wei. (6) to (9) are the other kind of check: the constants are computed offline, so any
    /// change to the formula fails them.
    function test_forward_market_G_equals_the_offline_integral() public view {
        assertEq(markets.marketView(fwd).G, G_END_EXP, unicode"G(end) = Σ_seg ⌊Δt·SCALE/M⌋ (WP Ch.1)");
    }

    /// (7) The forward-order market's three option `T` values equal the absolute values of the offline piecewise
    /// integral (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
    function test_forward_market_option_T_equals_the_offline_integral() public view {
        assertEq(markets.optionView(fwd, 0).T, T0_END_EXP, "T_0(end) (WP Ch.1)");
        assertEq(markets.optionView(fwd, 1).T, T1_END_EXP, "T_1(end) (WP Ch.1)");
        assertEq(markets.optionView(fwd, 2).T, T2_END_EXP, "T_2(end) (WP Ch.1)");
    }

    /// (8) The reverse-order market matches the same offline constants. Kept apart from (6) and (7):
    /// "both sides equal" plus "one side right" is what gives "both sides right", and each of those is its own test.
    function test_reverse_market_matches_the_same_offline_constants() public view {
        assertEq(markets.marketView(rev).G, G_END_EXP, "reverse order G(end) (WP Ch.1)");
        assertEq(markets.optionView(rev, 0).T, T0_END_EXP, "reverse order T_0(end) (WP Ch.1)");
        assertEq(markets.optionView(rev, 1).T, T1_END_EXP, "reverse order T_1(end) (WP Ch.1)");
        assertEq(markets.optionView(rev, 2).T, T2_END_EXP, "reverse order T_2(end) (WP Ch.1)");
    }

    /// (9) The weights of the five position keys equal the absolute values computed offline
    /// (WP Ch.1, "1.1 Risk Duration Integral (T_acc)": `P·T(end) − D`).
    function test_forward_market_position_weights_equal_the_offline_values() public view {
        assertEq(_pw(fwd, ALICE, 0), PW_ALICE_EXP, unicode"ALICE option 0 weight = P·T − D (WP Ch.1)");
        assertEq(_pw(fwd, BOB, 1), PW_BOB_EXP, "BOB option 1 weight (WP Ch.1)");
        assertEq(_pw(fwd, CAROL, 0), PW_CAROL_EXP, "CAROL option 0 weight (WP Ch.1)");
        assertEq(_pw(fwd, DAVE, 1), PW_DAVE_EXP, "DAVE option 1 weight (WP Ch.1)");
        assertEq(_pw(fwd, ALICE, 2), PW_ALICE2_EXP, "ALICE option 2 weight (WP Ch.1)");
    }

    function _pw(uint256 m, address u, uint8 i) private view returns (uint256) {
        return markets.claimInputs(m, u, uint8(InputKind.POSITION_WIN), i, 0).posWeight;
    }
}
