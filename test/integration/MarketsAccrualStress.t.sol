// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {PayIn, PayOut} from "../../src/interfaces/UnrigTypes.sol";

/// Accrual at scale (scaled down).
///
/// ----- What this file covers -----
/// 6 options, real uint256 amounts (not round numbers of wei), 2000 random entries and exits, checked against an exact
/// piecewise integral computed with `Fraction`.
///
/// With `SCALE == 1e36` and this fixture's `M ≈ 1.0e22`, `G(end) ≈ 1.6e22`.
/// The G update rounds each segment down (`⌊Δt·SCALE/M⌋`), losing at most 1 wei per segment, so
///   · even with a single segment, the relative error floor is `1 / 1.6e22 ≈ 6.1e−23`;
///   · over 2000 segments, `G` is measured 1004 wei off, 6.14e−20 relative; the six `T` are each 818 to 860 wei off,
///     9.8e−21 … 1.5e−20 relative.
/// More segments mean more error, so a run of a hundred thousand would only make this worse (around 1e−18).
///
/// ----- Why the hundred-thousand run is not done here -----
/// Every operation is a real transaction through Converter, Token and Markets; a hundred thousand of them will not run
/// in `forge test`. All parameters are listed here; to scale up, change only `NOPS` / `DTCAP` and recompute the
/// expected values:
///   `NOPS = 2000`, `NOPT = 6`, `NACT = 8`, `SEED = 0x5EED1234ABCD0001`,
///   `DTCAP = 31_000` (step `1 + r % DTCAP` seconds), `BUYCAP = 200e18` (buy-in `1e18 + r % BUYCAP`),
///   exit probability 30% (`r % 100 < 30`, the actor holds a position in that option, and `M − h ≥ 1e18`).
///   Actual run: 1451 buy-ins, 549 exits, last operation at `T0 + 30_178_876` seconds (95.7% of the 365-day window);
///   the 2000 operations take about 2 seconds in `forge test`.
///
/// ----- The random sequence is not a constant: each side generates it -----
/// `_rnd()` below is splitmix64, bit-identical to `Rng` in the offline computation.
/// So only expected values are written into this file; the sequence itself is generated separately on each side,
/// and nothing is copied back from the implementation's output.
/// The expected values come from two separate paths:
///   (A) fixed-point recurrence → `G_END_EXP`, `_expT()`, `_chkG()`, `_chkT()`;
///   (B) exact rational piecewise integral with `fractions.Fraction`, using the whitepaper formulas
///       (WP Ch.1, "1.1 Risk Duration Integral (T_acc)") → `GX_FLOOR`, `_exactFloorT()`.
contract MarketsAccrualStressTest is TestBase, Live {
    address constant CREATOR = address(0xC0);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant TEND = T0 + 365 days;
    uint256 constant NOPT = 6;
    uint256 constant NACT = 8;
    uint64 constant SEED = 0x5EED1234ABCD0001;
    uint256 constant ONE = 1e18;
    uint256 constant BUYCAP = 200e18;
    uint256 constant DTCAP = 31_000;

    /// Provable bound on the gap between path A and path B. The G update loses ≤ 1 wei per segment:
    /// `G` runs `NOPS` segments → `|ΔG| ≤ NOPS`; each `T_i` runs ≤ 360 segments of its own and also inherits the gap on
    /// the `G` side → `|ΔT| ≤ NOPS + 360`.
    /// Measured: `G` 1004, the six `T` 818 to 860 (all inside the band; the band is only 1.2e−19 relative to `G`).
    uint256 constant BAND_G = 2001;
    uint256 constant BAND_T = 2400;

    // ===== Offline-computed constants =====
    uint256 constant NOPS = 2000;
    uint256 constant G_END_EXP = 16_370_870_233_176_619_796_240;
    uint256 constant GX_FLOOR = 16_370_870_233_176_619_797_244;
    uint256 constant M_END_EXP = 10_221_050_743_502_970_595_676;
    uint256 constant NBUYIN_EXP = 1451;
    uint256 constant NEXIT_EXP = 549;

    function _expT() private pure returns (uint256[6] memory e) {
        e[0] = 67_866_915_473_994_427_904_059;
        e[1] = 68_746_069_387_185_780_067_276;
        e[2] = 80_698_678_932_904_952_191_707;
        e[3] = 57_522_852_025_619_356_068_666;
        e[4] = 64_949_214_245_388_932_353_077;
        e[5] = 83_717_356_335_946_867_052_733;
    }

    function _exactFloorT() private pure returns (uint256[6] memory e) {
        e[0] = 67_866_915_473_994_427_903_199;
        e[1] = 68_746_069_387_185_780_066_430;
        e[2] = 80_698_678_932_904_952_190_854;
        e[3] = 57_522_852_025_619_356_067_831;
        e[4] = 64_949_214_245_388_932_352_259;
        e[5] = 83_717_356_335_946_867_051_912;
    }

    uint256 constant NCHK = 19;

    /// Checkpoints: `G` after every 100 operations (path A fixed-point recurrence, computed offline)
    function _chkG() private pure returns (uint256[19] memory e) {
        e[0] = 8_178_591_936_237_404_768_960;
        e[1] = 9_950_366_144_507_634_995_469;
        e[2] = 10_995_764_215_181_238_774_818;
        e[3] = 11_747_060_729_020_749_092_548;
        e[4] = 12_343_032_341_851_086_242_127;
        e[5] = 12_863_346_005_910_928_598_348;
        e[6] = 13_226_014_814_904_828_398_102;
        e[7] = 13_650_025_937_703_991_341_528;
        e[8] = 13_970_515_353_752_151_977_241;
        e[9] = 14_261_648_955_712_715_110_087;
        e[10] = 14_513_680_737_035_238_238_148;
        e[11] = 14_738_137_884_386_350_497_703;
        e[12] = 14_979_082_658_065_036_748_888;
        e[13] = 15_197_850_492_860_519_434_694;
        e[14] = 15_372_013_240_173_766_840_879;
        e[15] = 15_567_065_387_935_257_114_969;
        e[16] = 15_740_067_985_275_051_200_577;
        e[17] = 15_908_819_437_285_765_914_627;
        e[18] = 16_073_484_046_893_011_489_477;
    }

    /// Checkpoints: the six `T` after every 100 operations, flattened as `j * 6 + i`
    function _chkT() private pure returns (uint256[114] memory e) {
        e[0] = 24_608_406_360_705_638_459_884;
        e[1] = 25_495_573_542_830_668_565_974;
        e[2] = 37_506_605_912_590_970_942_196;
        e[3] = 20_163_723_364_093_515_519_039;
        e[4] = 26_124_944_350_569_810_330_975;
        e[5] = 37_511_687_162_692_973_422_172;
        e[6] = 33_953_616_516_116_229_049_469;
        e[7] = 34_764_290_625_482_474_633_481;
        e[8] = 47_807_477_387_160_290_513_286;
        e[9] = 29_128_454_701_296_119_733_129;
        e[10] = 32_142_431_893_683_598_606_523;
        e[11] = 50_649_405_706_165_149_683_246;
        e[12] = 39_707_647_527_684_013_046_388;
        e[13] = 40_714_784_002_241_455_475_732;
        e[14] = 53_213_261_763_358_119_695_246;
        e[15] = 34_574_603_504_030_073_849_304;
        e[16] = 36_454_595_369_776_485_767_775;
        e[17] = 55_668_873_036_575_127_466_466;
        e[18] = 43_378_579_739_096_486_576_596;
        e[19] = 44_575_266_368_211_065_449_020;
        e[20] = 57_458_130_064_272_593_532_047;
        e[21] = 38_220_645_177_061_436_290_938;
        e[22] = 40_600_415_858_362_593_089_463;
        e[23] = 58_848_423_705_320_507_110_587;
        e[24] = 46_622_334_034_328_875_506_897;
        e[25] = 48_292_050_004_664_474_675_208;
        e[26] = 60_902_714_218_167_593_448_741;
        e[27] = 40_478_930_212_238_040_451_349;
        e[28] = 43_472_725_262_625_283_990_985;
        e[29] = 61_621_007_891_272_443_858_850;
        e[30] = 49_255_133_441_878_660_807_955;
        e[31] = 51_283_566_566_248_675_791_352;
        e[32] = 63_706_837_025_832_184_865_061;
        e[33] = 42_577_175_702_318_780_207_318;
        e[34] = 45_957_125_256_580_191_136_460;
        e[35] = 64_398_302_811_598_062_473_469;
        e[36] = 51_272_636_861_145_070_956_421;
        e[37] = 53_259_945_751_804_187_102_189;
        e[38] = 65_294_481_471_453_210_940_453;
        e[39] = 44_142_912_233_490_182_374_873;
        e[40] = 47_793_024_490_127_978_099_449;
        e[41] = 66_412_136_462_611_808_628_375;
        e[42] = 53_577_025_281_355_380_392_681;
        e[43] = 55_484_931_320_690_587_816_535;
        e[44] = 67_151_572_288_404_031_189_150;
        e[45] = 45_982_664_590_404_684_662_544;
        e[46] = 50_100_012_056_488_149_504_243;
        e[47] = 68_722_045_334_845_044_073_719;
        e[48] = 55_304_672_113_380_528_362_568;
        e[49] = 57_203_190_674_914_196_201_871;
        e[50] = 68_613_095_979_258_511_152_215;
        e[51] = 47_238_108_893_459_734_109_752;
        e[52] = 51_818_444_571_684_426_574_295;
        e[53] = 70_608_818_470_409_279_831_714;
        e[54] = 56_982_324_778_396_935_193_753;
        e[55] = 58_838_293_485_924_000_274_990;
        e[56] = 69_945_320_530_093_464_823_896;
        e[57] = 48_310_580_489_267_195_769_642;
        e[58] = 53_413_924_798_130_541_980_723;
        e[59] = 72_217_237_635_403_620_427_441;
        e[60] = 58_342_482_671_905_279_179_854;
        e[61] = 60_184_465_352_878_139_685_614;
        e[62] = 71_168_245_802_283_181_096_236;
        e[63] = 49_265_046_988_041_505_960_055;
        e[64] = 54_909_869_640_688_177_165_455;
        e[65] = 73_524_339_453_530_835_557_996;
        e[66] = 59_469_224_332_339_020_444_093;
        e[67] = 61_326_934_810_843_964_416_405;
        e[68] = 72_279_634_065_237_127_924_816;
        e[69] = 50_191_032_417_193_014_883_779;
        e[70] = 56_200_154_258_566_885_148_323;
        e[71] = 74_719_282_338_890_273_400_544;
        e[72] = 60_714_927_007_309_138_267_684;
        e[73] = 62_537_183_771_736_992_461_332;
        e[74] = 73_480_267_099_772_856_398_484;
        e[75] = 51_196_923_086_379_526_601_725;
        e[76] = 57_547_945_394_164_215_419_360;
        e[77] = 75_989_683_796_311_272_860_071;
        e[78] = 61_882_890_382_799_391_728_036;
        e[79] = 63_556_821_492_348_863_085_965;
        e[80] = 74_634_862_956_538_016_549_289;
        e[81] = 52_143_533_264_877_916_078_786;
        e[82] = 58_708_336_612_866_233_012_591;
        e[83] = 77_140_201_820_539_913_852_660;
        e[84] = 62_777_621_321_954_928_331_584;
        e[85] = 64_369_092_760_330_260_307_194;
        e[86] = 75_571_053_829_651_786_733_340;
        e[87] = 52_908_686_847_539_253_692_588;
        e[88] = 59_633_074_007_171_287_030_415;
        e[89] = 78_058_065_610_727_784_578_847;
        e[90] = 63_770_891_840_939_295_951_756;
        e[91] = 65_245_455_796_320_035_150_958;
        e[92] = 76_629_768_788_300_901_687_205;
        e[93] = 53_755_628_548_516_648_180_728;
        e[94] = 60_660_497_659_429_283_837_430;
        e[95] = 79_151_949_805_910_245_631_717;
        e[96] = 64_639_953_188_989_779_804_396;
        e[97] = 65_998_489_952_722_608_228_456;
        e[98] = 77_577_599_673_300_046_199_096;
        e[99] = 54_520_064_589_775_637_508_242;
        e[100] = 61_578_782_511_571_077_557_591;
        e[101] = 80_135_142_014_705_605_086_540;
        e[102] = 65_497_826_099_074_952_457_147;
        e[103] = 66_750_471_146_960_593_745_659;
        e[104] = 78_468_823_972_131_003_903_067;
        e[105] = 55_275_602_262_113_883_607_648;
        e[106] = 62_462_382_686_349_094_064_560;
        e[107] = 81_091_418_956_566_461_310_585;
        e[108] = 66_344_786_087_397_503_790_532;
        e[109] = 67_466_389_597_100_547_802_891;
        e[110] = 79_291_034_297_595_407_729_325;
        e[111] = 56_063_915_417_761_062_023_915;
        e[112] = 63_345_176_219_504_706_324_484;
        e[113] = 82_001_607_948_662_218_981_650;
    }

    function _expW() private pure returns (uint256[6] memory e) {
        e[0] = 1_663_047_750_518_545_556_235;
        e[1] = 1_920_002_265_692_669_533_156;
        e[2] = 1_814_083_909_572_154_467_117;
        e[3] = 1_721_443_978_175_917_981_126;
        e[4] = 1_605_206_709_092_240_552_260;
        e[5] = 1_497_266_130_451_442_505_782;
    }

    uint256 mid;
    uint64 rng;

    /// Principal ledger kept by this test itself: it decides how much the next exit takes and is not read from the
    /// contract. It applies the same additions and subtractions as `P[who][o]` in the offline computation, so all three
    /// (this test, Python path A, Python path B) follow the same sequence, while each computes its own `T` and `G`.
    uint256[NOPT][NACT] internal ownP;
    uint256 internal selfM;
    uint256 internal nBuyIn;
    uint256 internal nExit;

    uint256[NCHK] internal chkG;
    uint256[NCHK * NOPT] internal chkT;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function actor(uint256 i) internal pure returns (address) {
        return address(uint160(0xAC0000 + i));
    }

    /// splitmix64: bit-identical to `Rng.next()` in the offline computation
    function _rnd() private returns (uint256) {
        unchecked {
            rng = rng * 6364136223846793005 + 1442695040888963407;
            uint64 z = rng;
            z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9;
            z = (z ^ (z >> 27)) * 0x94D049BB133111EB;
            z = z ^ (z >> 31);
            return uint256(z);
        }
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        for (uint256 i = 0; i < NACT; ++i) {
            fund(actor(i));
        }
        mid = createMarket(CREATOR, 0, uint40(T0), uint40(TEND), uint8(NOPT));

        rng = SEED;
        uint256 t = T0;
        uint256 chk;
        for (uint256 k = 0; k < NOPS; ++k) {
            uint256 dt = 1 + (_rnd() % DTCAP);
            uint256 who = _rnd() % NACT;
            uint256 o = _rnd() % NOPT;
            uint256 roll = _rnd() % 100;
            uint256 amt = _rnd();
            t += dt;
            require(t < TEND, "timeline ran past the window: lower NOPS or DTCAP");
            vm.warp(t);

            uint256 hmax = ownP[who][o];
            if (selfM - hmax < ONE) hmax = selfM > ONE ? selfM - ONE : 0;
            if (roll < 30 && hmax >= 1) {
                uint256 h = 1 + (amt % hmax);
                vm.prank(actor(who));
                markets.exit(mid, uint8(o), 0, h, 0, PayOut(false, false));
                ownP[who][o] -= h;
                selfM -= h;
                ++nExit;
            } else {
                uint256 a = ONE + (amt % BUYCAP);
                vm.prank(actor(who));
                markets.buyIn(mid, uint8(o), a, address(0), PayIn.STABLE);
                ownP[who][o] += a;
                selfM += a;
                ++nBuyIn;
            }
            if ((k + 1) % 100 == 0 && (k + 1) < NOPS) {
                chkG[chk] = markets.marketView(mid).G;
                for (uint256 i = 0; i < NOPT; ++i) {
                    chkT[chk * NOPT + i] = markets.optionView(mid, uint8(i)).T;
                }
                ++chk;
            }
        }
        require(chk == NCHK, "checkpoint count mismatch");

        vm.warp(TEND);
        for (uint256 i = 0; i < NOPT; ++i) {
            markets.finalizeOption(mid, uint8(i));
        }
    }

    // ===== Preconditions: they only show this run is non-degenerate and do not catch defects =====

    /// The sequence really ran as the constants assume: operation counts, final principal, all six options used and
    /// finalized. Changing `SEED`, `NOPS`, `DTCAP` or the exit probability without recomputing the expected values
    /// fails here first, instead of the expected values below being quietly checked against a different sequence.
    function test_premise_the_random_sequence_is_the_one_the_constants_were_built_from() public view {
        assertEq(nBuyIn, NBUYIN_EXP, "precondition: buy-in count");
        assertEq(nExit, NEXIT_EXP, "precondition: exit count");
        assertEq(selfM, M_END_EXP, "precondition: final total principal tracked by this test");
        assertEq(uint256(markets.marketView(mid).usedCount), NOPT, "precondition: all six options bought into");
        assertEq(uint256(markets.marketView(mid).finalizedCount), NOPT, "precondition: all six options finalized");
    }

    /// Amounts really are "real uint256", not whole multiples of `1e18`: no option's final principal is a multiple of
    /// `1e18`. With whole amounts `(t − tG)·SCALE % M` divides evenly more often, and the round-down in the G and T
    /// updates would mostly have nothing to drop.
    function test_premise_amounts_are_not_round_numbers() public view {
        uint256 ragged;
        for (uint256 i = 0; i < NOPT; ++i) {
            if (markets.optionView(mid, uint8(i)).W % ONE != 0) ++ragged;
        }
        assertEq(ragged, NOPT, "precondition: no option's final principal is a multiple of 1e18");
    }

    /// The principal is not concentrated in one option: every `p_i` is well inside (0, 1), so the `1 − p_i` in the
    /// T_acc rate (WP Ch.1, "1.1 Risk Duration Integral (T_acc)") really matters.
    function test_premise_principal_is_spread_over_all_six_options() public view {
        uint256[NOPT] memory w = _expW();
        for (uint256 i = 0; i < NOPT; ++i) {
            assertEq(markets.optionView(mid, uint8(i)).W, w[i], string.concat("precondition: W_", _u(i)));
            assertGe(w[i] * 100, M_END_EXP * 10, string.concat("precondition: option ", _u(i), unicode" share ≥ 10%"));
            assertLe(w[i] * 100, M_END_EXP * 25, string.concat("precondition: option ", _u(i), unicode" share ≤ 25%"));
        }
    }

    /// Path A's constants fall inside the band around path B's true values (exact piecewise integral with
    /// `fractions.Fraction`). This shows `G_END_EXP` and `_expT()` were not copied back from the implementation.
    function test_premise_constants_match_the_exact_rational_integral() public pure {
        assertLe(G_END_EXP, GX_FLOOR + BAND_G, unicode"G gap upper bound ≤ segment count");
        assertGe(G_END_EXP + BAND_G, GX_FLOOR, unicode"G gap lower bound ≥ −segment count");
        uint256[NOPT] memory a = _expT();
        uint256[NOPT] memory b = _exactFloorT();
        for (uint256 i = 0; i < NOPT; ++i) {
            assertLe(a[i], b[i] + BAND_T, string.concat("T_", _u(i), " gap upper bound"));
            assertGe(a[i] + BAND_T, b[i], string.concat("T_", _u(i), " gap lower bound"));
        }
    }

    // ===== Tests that catch defects =====

    /// (1) After 2000 random entries and exits, `G(end)` equals the offline piecewise integral to the wei.
    /// (WP Ch.1, "1.1 Risk Duration Integral (T_acc)"; the G update `⌊Δt·SCALE/M⌋` per segment)
    function test_stress_G_at_end_equals_the_offline_integral() public view {
        assertEq(markets.marketView(mid).G, G_END_EXP, unicode"G(end) = Σ_seg ⌊Δt·SCALE/M⌋");
    }

    /// (2) `T(end)` of each of the six options equals the offline piecewise integral to the wei.
    /// (WP Ch.1, "1.1 Risk Duration Integral (T_acc)"; the T update: `⌊Δt·SCALE/W⌋` minus the increase in G,
    /// floored at 0)
    /// Each of the six has 282 to 357 segments and changes slope hundreds of times: the most finely segmented `T` test
    /// in this project.
    function test_stress_every_option_T_at_end_equals_the_offline_integral() public view {
        uint256[NOPT] memory e = _expT();
        for (uint256 i = 0; i < NOPT; ++i) {
            assertEq(
                markets.optionView(mid, uint8(i)).T,
                e[i],
                string.concat("T_", _u(i), unicode"(end) = ∫(1−p)/W·SCALE·dt")
            );
        }
    }

    /// (3) `G` also matches to the wei after every 100 operations (19 checkpoints): step-by-step agreement over
    /// thousands of operations.
    /// `assertEq` stops at the first mismatch, so the checkpoint reported is the earliest one that diverges.
    function test_stress_G_matches_the_offline_recursion_at_every_checkpoint() public view {
        uint256[NCHK] memory e = _chkG();
        for (uint256 j = 0; j < NCHK; ++j) {
            assertEq(chkG[j], e[j], string.concat("G diverges after operation ", _u((j + 1) * 100), ""));
        }
    }

    /// (4) The six options' `T` also match to the wei after every 100 operations.
    function test_stress_option_T_matches_the_offline_recursion_at_every_checkpoint() public view {
        uint256[NCHK * NOPT] memory e = _chkT();
        for (uint256 j = 0; j < NCHK; ++j) {
            for (uint256 i = 0; i < NOPT; ++i) {
                assertEq(
                    chkT[j * NOPT + i],
                    e[j * NOPT + i],
                    string.concat("T_", _u(i), " diverges after operation ", _u((j + 1) * 100), "")
                );
            }
        }
    }

    /// (5) Final total principal = the sum of the six options' principal = the ledger kept by this test.
    /// `M` is the denominator of the G rate and of `p_i` in the T_acc rate
    /// (WP Ch.1, "1.1 Risk Duration Integral (T_acc)"); if it is wrong, both checks above are meaningless.
    /// The expected value comes from this test's own ledger (`selfM`, which does not depend on the contract), not from
    /// `marketView`.
    function test_stress_total_principal_equals_the_independently_tracked_sum() public view {
        assertEq(markets.marketView(mid).totalPrincipal, M_END_EXP, "M(end) = the principal ledger kept by this test");
    }
}
