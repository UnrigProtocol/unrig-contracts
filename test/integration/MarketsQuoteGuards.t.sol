// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {Markets} from "../../src/Markets.sol";
import {PayIn, PayOut, QuoteCode} from "../../src/interfaces/UnrigTypes.sol";
import {NetBelowMin} from "../../src/interfaces/UnrigErrors.sol";

/// # Quote snapshot, 512-bit intermediate, `minNet` sandwich protection
///
/// Two read paths that share the same source are wrong together and still equal to the wei.
/// Every expected value in this file is a decimal constant computed offline from the whitepaper:
///   · `lnWad` is Solady's polynomial replicated step by step in Python integer arithmetic;
///   · the exact value of the penalty formula (WP Ch.1, "1.2 Early Exit and Penalty Pricing") is computed separately
///     with 80-digit `decimal`, to give the penalty a true-value band;
///   · G / T are computed from the two recurrences.
/// The pipeline was first checked against the three constants of `test/integration/MarketsExitCash.t.sol`
/// (`ratio = 1333333333333333332`, `ln = 287682072451780928`, `pen = 86304621735534278748`); only after it reproduced
/// them digit for digit was it used for the new constants in this file.
///
/// No expected value is obtained by calling a function of the contract under test: nowhere below is `quoteExit` or
/// `quoteBuyIn` compared with another read path.
///
/// ── Three defects, three separate fixtures (one contract and one setUp each) ──
///   · `MarketsQuoteSnapTest`      : `quoteBuyIn` returns `snap = 0` instead of `snap = _snapAt(mid, i)`
///   · `MarketsExitWideMulTest`    : `(d * (pp − h)) / pp` instead of `fullMulDiv(d, pp − h, pp)`
///   · `MarketsMinNetSandwichTest` : `r.net > minNet` instead of `r.net < minNet`
///
/// ── Covered elsewhere ──
/// `quoteBuyIn` computing `reserveRequested` as `20 * _usd(...)` instead of `10 * _usd(...)` is caught by
/// `test_quote_reserve_is_ten_times_the_usd_value` in `test/integration/MarketsReserveSplit.t.sol` (quote side,
/// expected value `10 × BUY_A` from WP Ch.6, "Total Supply and Issuance"); the execution side is
/// `test_stored_reserve_is_ten_times_the_usd_value_on_the_eth_leg` (ETH leg, `10 × ethUsdValue`). Both expected values
/// are the whitepaper's 10x rule applied to a principal the test chooses, not one read path compared with another, so
/// this file does not repeat them.
/// The exit penalty closed form is in `MarketsExitCash.t.sol`, the three-way reserve split in
/// `MarketsReserveSplit.t.sol`, repeated promoter claims in `RefClaimReplay.t.sol`, and MarketFactory as a whole in
/// `MarketFactoryCreate.t.sol`; this file does not touch any of them.
///
/// One assertion per test; `precondition: ...` assertions only show the fixture is not degenerate and do not catch
/// the defect themselves.

// ══════════════════════════════════════════════════════════════════════════════
// The quoted entry snapshot must match the executed buy-in
// ══════════════════════════════════════════════════════════════════════════════
//
// `quoteBuyIn` reports `snap`, the T that this buy-in will record into `q.D`. If it reports 0, the user enters
// expecting weight to accrue from zero, and the actual allocation weight `P·T(end) − D` is far below what was
// expected (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
//
// This family is the easiest to write as a same-source comparison: comparing the `snap` from `quoteBuyIn` with the one
// `Lens` forwards (as `test_lensMkt_quotes_match_markets` in `test/integration/LensMarkets.t.sol` does). Both sides
// read the same `_snapAt`, so they are still equal when both report 0. Here both sides are checked against an offline
// expected value:
//   (1) quote side:     `quoteBuyIn(...).snap`                       == `SNAP_EXP`
//   (2) execution side: increase in `pos[k].D` after the buy-in      == `BUY_DAVE · SNAP_EXP`
// `SNAP_EXP` is computed offline from the two recurrences; see the derivation above the constants.
contract MarketsQuoteSnapTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant DAVE = address(0xDA7E);

    uint256 constant T0 = 1_700_000_000;
    /// Fixed-point pricing scale SCALE (`W_SCALE`), WP Ch.1, "1.1 Risk Duration Integral (T_acc)"
    uint256 constant WSCALE = 1e36;
    uint256 constant DT = 5 days; // = 432000 seconds

    // ───── Fixture inputs (all chosen by this test) ─────
    // Both principals deliberately carry an odd remainder so that both `⌊⌋` are really exercised (see
    // `test_premise_pricing_inputs_and_both_floors_are_live`)
    uint256 constant BUY_BOB = 100_000_000_000_000_001_207; // option 0
    uint256 constant BUY_CAROL = 300_000_000_000_000_000_913; // option 1
    uint256 constant M_EXP = 400_000_000_000_000_002_120; // = sum of the two (the denominator in p = W / M)
    uint256 constant BUY_DAVE = 50_000_000_000_000_000_077; // the buy-in that enters 5 days later

    // ══════════════════════════════════════════════════════════════════
    // Expected values: computed offline
    // ══════════════════════════════════════════════════════════════════
    //
    // WP Ch.1, "1.1 Risk Duration Integral (T_acc)":
    //   G(t) = G(tG) + ⌊(t − tG)·SCALE / M⌋            (M = current total principal of the market)
    //   inc  = ⌊(t − tI)·SCALE / W⌋                     (W = current principal of this option)
    //   T(t) = T(tI) + (inc − ΔG)   when inc > ΔG       (i.e. the whitepaper's (1 − p)/W)
    //
    // In this fixture both buy-ins land at t = T0 (same block, G has not started moving, so G(T0) = 0 and GI₀ = 0);
    // the snapshot is taken 5 days later, t − tG = t − tI = 432000:
    //   G(t1) = ⌊432000·1e36 / 400000000000000002120⌋ = 1079999999999999994276
    //   inc   = ⌊432000·1e36 / 100000000000000001207⌋ = 4319999999999999947857
    //   T (t1)= 4319999999999999947857 − 1079999999999999994276
    //         = 3239999999999999953581
    // Neither division is exact (remainders 60000000000062936601 and 12134880), so the direction of ⌊⌋ is really
    // exercised; `test_premise_pricing_inputs_and_both_floors_are_live` asserts both remainders.
    uint256 constant G_EXP = 1_079_999_999_999_999_994_276;
    uint256 constant INC_EXP = 4_319_999_999_999_999_947_857;
    uint256 constant SNAP_EXP = 3_239_999_999_999_999_953_581;
    /// Execution side: `q.D += amount · tv`. 50000000000000000077 × SNAP_EXP
    uint256 constant D_DAVE_EXP = 161_999_999_999_999_997_928_529_999_999_999_996_425_737;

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
        END = uint40(T0 + 365 days);
        mid = createMarket(CREATOR, 0, START, END, 3);

        // two buy-ins in the same block; G has not started moving
        vm.prank(BOB);
        markets.buyIn(mid, 0, BUY_BOB, address(0), PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(mid, 1, BUY_CAROL, address(0), PayIn.STABLE);

        vm.warp(T0 + DT);
    }

    // ───────────── Preconditions: only show the fixture is not degenerate ─────────────

    /// The two pricing inputs (M, W₀) are the numbers the constants assume, and both ⌊⌋ are live.
    /// If this test fails, the expected values of the two tests below are void, so it has to hold first.
    function test_premise_pricing_inputs_and_both_floors_are_live() public view {
        assertEq(
            markets.marketView(mid).totalPrincipal,
            M_EXP,
            "precondition: M = sum of the two principals (the denominator in p = W / M, WP Ch.1)"
        );
        assertEq(markets.optionView(mid, 0).W, BUY_BOB, unicode"precondition: W₀ = BOB's principal");
        assertTrue(
            (DT * WSCALE) % M_EXP != 0, unicode"precondition: G's ⌊⌋ is live (Δt·SCALE not divisible by M)"
        );
        assertTrue(
            (DT * WSCALE) % BUY_BOB != 0, unicode"precondition: T's ⌊⌋ is live (Δt·SCALE not divisible by W₀)"
        );
    }

    /// The expected constants agree and are non-degenerate: `SNAP_EXP = inc − ΔG`, and it is not 0. With
    /// `SNAP_EXP == 0`, reporting `snap` and reporting 0 give exactly the same number and the whole file would pass
    /// either way.
    function test_premise_expected_snapshot_is_not_zero() public pure {
        assertEq(INC_EXP - G_EXP, SNAP_EXP, unicode"precondition: the three constants agree (T = inc − ΔG, WP Ch.1)");
        assertTrue(SNAP_EXP != 0, "precondition: expected snapshot nonzero, else same as reporting 0");
        assertTrue(SNAP_EXP < INC_EXP, unicode"precondition: the ΔG subtraction really applies (p is not 0)");
    }

    /// The expected constants really are what the two recurrences give, not copied from the implementation: both
    /// recurrences are recomputed here in the test (`SCALE`, `DT`, `M_EXP`, `BUY_BOB` are whitepaper definitions and
    /// inputs chosen by this test; none is read from a contract) and matched against the hard-coded decimal constants.
    function test_premise_constants_match_the_spec_recurrence() public pure {
        assertEq((DT * WSCALE) / M_EXP, G_EXP, unicode"precondition: G = ⌊Δt·SCALE/M⌋");
        assertEq((DT * WSCALE) / BUY_BOB, INC_EXP, unicode"precondition: inc = ⌊Δt·SCALE/W⌋");
    }

    // ───────────── Tests that catch the defect: quote side and execution side ─────────────

    /// (1) Quote side. The entry snapshot reported by `quoteBuyIn` == the T computed offline.
    ///
    /// The expected value is an offline constant, not "equal to what `Lens` forwards": with that approach, when
    /// `snap = 0` both sides are 0, equal to the wei, and the test proves nothing.
    function test_quote_snapshot_equals_the_spec_T() public view {
        (uint8 code, uint256 snap,) = markets.quoteBuyIn(mid, 0, BUY_DAVE);
        assertEq(uint256(code), 0, "precondition: quote gate is open, else the other two values are 0");

        assertEq(snap, SNAP_EXP, unicode"quoted entry snapshot = ⌊Δt·SCALE/W⌋ − ΔG (WP Ch.1)");
    }

    /// (2) Execution side. Actually buy in; the `amount · tv` added to `pos[k].D` uses the same T.
    ///
    /// Kept separate from (1): if (1) were fooled by the quote and the execution each being wrong in its own way, this
    /// test still fails. The expected value `BUY_DAVE · SNAP_EXP` is also an offline constant (`q.D += amount·tv`).
    function test_executed_buy_in_records_the_same_spec_T() public {
        vm.prank(DAVE);
        markets.buyIn(mid, 0, BUY_DAVE, address(0), PayIn.STABLE);

        assertEq(
            markets.positionView(mid, DAVE, 0, 0).D,
            D_DAVE_EXP,
            unicode"recorded snapshot D = amount · T, with the same T as the quote"
        );
    }
}

// ══════════════════════════════════════════════════════════════════════════════
// The intermediate of the exit's `Dn` update must be computed in 512 bits
// ══════════════════════════════════════════════════════════════════════════════
//
// `Dn = fullMulDiv(D, P − h, P)`. `D` can reach ~1e74 and `P − h` ~1e37, so the product reaches ~1e111.
// With a plain `(d * (pp - h)) / pp` instead, the two give identical results at ordinary magnitudes; they only differ
// once the intermediate product is pushed past 2²⁵⁶. Then the 256-bit multiplication overflows, and a partial exit of
// a large position fails permanently with the principal stuck (violating WP Ch.1, "1.2 Early Exit and Penalty
// Pricing").
//
// ── How `d` is pushed up ──
// `d = Σ amount·T`. T grows by `SCALE/W − SCALE/M` per second (WP Ch.1, "1.1 Risk Duration Integral (T_acc)"),
// so option 0 first gets a W of only 1 wei against 1e24 on the other side, which lifts T to ~1e36 in one second.
// A large holder then enters at that T: `d ≈ 1e24 · 1e36 = 1e60`, `d·(pp − h) ≈ 1.87e84 ≈ 1.6e7 × 2²⁵⁶`.
//
// ── Why a low-level call followed by a state read ──
// An implementation using 256-bit multiplication panics on overflow in `_exitWrite`, and the whole exit reverts.
// Calling `markets.exit(...)` directly would make the test fail only as a revert, and a revert does not count as
// catching the defect. So a low-level `call` swallows the revert (its return value is not asserted), and the state
// is read after the exit and compared with offline constants: with `fullMulDiv`, `q.D` becomes `DN_EXP`; with the
// 256-bit version it stays at `D_EXP`. The failure lands on an `assertEq` value assertion, with both numbers in the
// message.
contract MarketsExitWideMulTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant ALICE = address(0xA11CE); // 1 wei on option 0, keeps W low
    address constant CAROL = address(0xCA401); // principal on the other side, option 1
    address constant BOB = address(0xB0B); // the large holder; the position key under test

    uint256 constant T0 = 1_700_000_000;

    // ───── Fixture inputs (all chosen by this test) ─────
    // (scale SCALE = W_SCALE = 1e36, see the derivation of the expected values below)
    uint256 constant DUST = 1; // ALICE's 1 wei on option 0
    uint256 constant BUY_CAROL = 1_000_000_000_000_000_000_000_000; // 1e24, option 1 (the other side)
    uint256 constant BUY_BOB_1 = 1_000_000_000_000_000_000_000_000; // 1e24, option 0, enters at t1
    uint256 constant BUY_BOB_2 = 700_000_000_000_000_000_001_207; // 7e23 + 1207, option 0, enters at t2
    uint256 constant PP = 1_700_000_000_000_000_000_001_207; // = sum of the two
    uint256 constant H = 600_000_000_000_000_000_000_913; // partial exit amount, with an odd remainder

    // ══════════════════════════════════════════════════════════════════
    // Expected values: computed offline
    // ══════════════════════════════════════════════════════════════════
    //
    // Timeline: t0 = T0          (ALICE 1 wei + CAROL 1e24, same block)
    //           t1 = T0 + 1      (BOB's first buy-in)
    //           t2 = t1 + 3600   (BOB's second buy-in)
    //           t3 = t2 + 3600   (BOB exits)
    //
    // Computed:
    //   T(t1) = ⌊1·SCALE/1⌋ − ⌊1·SCALE/(1e24+1)⌋
    //         = 1000000000000000000000000000000000000 − 999999999999
    //         =  999999999999999999999999000000000001
    //   T(t2) = T(t1) + ⌊3600·SCALE/(1e24+1)⌋ − ⌊3600·SCALE/(2e24+1)⌋
    //         = T(t1) + 1800000000000000
    //         = 1000000000000000000001799000000000001
    //
    // `q.D += amount·tv`:
    //   D = 1e24·T(t1) + (7e23+1207)·T(t2)
    //     = 1700000000000000000002465300000000001700002171393000000001207
    //
    // `Dn = ⌊D·(P − h)/P⌋` (512-bit intermediate):
    //   D·(P − h) = 1870000000000000000003211630000000001870003113330500000001827500638389542000000354858
    //             ≈ 1.6149635e7 × 2²⁵⁶      ← the intermediate product really is beyond 2²⁵⁶ (asserted by
    //                                         `test_premise_the_intermediate_product_really_exceeds_256_bits`)
    //   Dn        = 1100000000000000000001108194117647059923530456317764705882646
    //   (`D·(P−h) mod P = 1599377614000000000001136 ≠ 0`, so the ⌊⌋ is really exercised too)
    uint256 constant T_AT_T1 = 999_999_999_999_999_999_999_999_000_000_000_001;
    uint256 constant T_AT_T2 = 1_000_000_000_000_000_000_001_799_000_000_000_001;
    uint256 constant D_EXP = 1_700_000_000_000_000_000_002_465_300_000_000_001_700_002_171_393_000_000_001_207;
    uint256 constant DN_EXP = 1_100_000_000_000_000_000_001_108_194_117_647_059_923_530_456_317_764_705_882_646;

    uint40 START;
    uint40 END;
    uint256 mid;
    uint256 t1;
    uint256 t2;
    uint256 t3;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        fund(ALICE);
        fund(CAROL);
        fund(BOB);

        START = uint40(T0);
        END = uint40(T0 + 365 days);
        mid = createMarket(CREATOR, 0, START, END, 3);

        // t0: option 0 has only 1 wei and option 1 has 1e24, so T₀ climbs at SCALE/1 per second
        vm.prank(ALICE);
        markets.buyIn(mid, 0, DUST, address(0), PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(mid, 1, BUY_CAROL, address(0), PayIn.STABLE);

        t1 = T0 + 1;
        vm.warp(t1);
        vm.prank(BOB);
        markets.buyIn(mid, 0, BUY_BOB_1, address(0), PayIn.STABLE);

        t2 = t1 + 3600;
        vm.warp(t2);
        vm.prank(BOB);
        markets.buyIn(mid, 0, BUY_BOB_2, address(0), PayIn.STABLE);

        t3 = t2 + 3600;
        vm.warp(t3);
    }

    /// Exits but swallows the revert: the 256-bit version panics on overflow in the `Dn` step, and calling
    /// `markets.exit(...)` directly would only fail as a revert, which does not count. The state is read afterwards.
    function _tryExit(uint256 h) internal returns (bool ok) {
        vm.prank(BOB);
        // Return value not asserted: the defect must be caught by the value assertions below, not by a failed call
        (ok,) = address(markets)
            .call(abi.encodeCall(Markets.exit, (mid, uint8(0), uint32(0), h, uint256(0), PayOut(false, false))));
    }

    // ───────────── Preconditions: only show the fixture is not degenerate ─────────────

    /// The fixture's three inputs are in place: option 0's W = 1 wei + the two large buy-ins, BOB's `pp` is the sum of
    /// the two, and `pos[k].D` is exactly the number computed from the two T values.
    function test_premise_position_is_loaded_as_computed() public view {
        assertEq(markets.positionView(mid, BOB, 0, 0).P, PP, "precondition: pp = sum of BOB's two principals");
        assertEq(T_AT_T1 + 1_800_000_000_000_000, T_AT_T2, unicode"precondition: T constants agree (ΔT over 3600 s)");
        assertEq(BUY_BOB_1 * T_AT_T1 + BUY_BOB_2 * T_AT_T2, D_EXP, unicode"precondition: D_EXP = Σ amount·T");
    }

    /// The key non-degeneracy check: with these inputs `d × (pp − h)` really exceeds 2²⁵⁶.
    ///
    /// The product cannot be written out (writing it would itself overflow), so the criterion is
    /// `D_EXP > ⌊(2²⁵⁶ − 1) / (pp − h)⌋`, which holds exactly when `D_EXP·(pp − h) > 2²⁵⁶ − 1`.
    /// If this test fails, the fixture has fallen back to ordinary magnitudes, where 512-bit and 256-bit arithmetic
    /// give the same result and `test_exit_records_the_512bit_floor` would pass either way.
    function test_premise_the_intermediate_product_really_exceeds_256_bits() public pure {
        uint256 ppMinusH = PP - H;
        assertTrue(ppMinusH != 0, unicode"precondition: partial exit, pp − h nonzero");
        assertTrue(
            D_EXP > type(uint256).max / ppMinusH,
            unicode"precondition: d × (pp − h) exceeds 2²⁵⁶, so 256-bit multiplication must overflow on these inputs"
        );
        assertTrue(DN_EXP < type(uint256).max, "precondition: quotient fits in 256 bits (fullMulDiv must not revert)");
    }

    /// Remainder-side check of `DN_EXP`, and the `Dn` step's ⌊⌋ is live.
    ///
    /// `Dn = ⌊D·(pp − h)/pp⌋` is equivalent to: there is a `rem ∈ [0, pp)` with `D·(pp − h) = Dn·pp + rem`.
    /// Both sides exceed 256 bits and cannot be written in Solidity, but the remainder side can: `mulmod` reduces a
    /// 512-bit intermediate by design, and as a native EVM opcode it shares no code with the `fullMulDiv` under test.
    /// So this test checks `D·(pp − h) mod pp == rem` and requires `rem ≠ 0`; the latter shows the `Dn` step's ⌊⌋ is
    /// really exercised (with a zero remainder, rounding up and rounding down give the same number).
    /// The quotient side is checked against `DN_EXP` directly by `test_exit_records_the_512bit_floor`.
    function test_premise_DN_EXP_is_the_spec_floor() public pure {
        uint256 rem = 1_599_377_614_000_000_000_001_136;
        assertTrue(rem != 0 && rem < PP, unicode"precondition: the Dn step's ⌊⌋ is live (remainder in [1, pp))");
        assertEq(
            mulmod(D_EXP, PP - H, PP),
            rem,
            unicode"precondition: D·(pp − h) mod pp == rem (remainder of the Dn step)"
        );
    }

    // ───────────── Tests that catch the defect ─────────────

    /// (1) After the exit, `pos[k].D` == the 512-bit `⌊D·(P − h)/P⌋`.
    ///
    /// Correct: `fullMulDiv` uses 512 bits and `q.D` ends at `DN_EXP`.
    /// With `(d * (pp - h)) / pp`, the 256-bit multiplication panics on overflow, the whole exit reverts and `q.D`
    /// stays at `D_EXP`; this `assertEq` fails on the spot, with both numbers in the message.
    function test_exit_records_the_512bit_floor() public {
        _tryExit(H);

        assertEq(
            markets.positionView(mid, BOB, 0, 0).D,
            DN_EXP,
            unicode"Dn = ⌊D·(P − h)/P⌋, with a 512-bit intermediate"
        );
    }

    /// (2) This large partial exit must actually go through.
    /// Kept separate from (1): principal stuck in the position (violating WP Ch.1, "1.2 Early Exit and Penalty
    /// Pricing") is the direct harm of this defect, so it is measured on its own through the position principal.
    /// With the 256-bit version the exit reverts, `pos[k].P` stays `PP` ≠ `PP − H`, and the value assertion fails.
    function test_large_partial_exit_is_not_bricked() public {
        _tryExit(H);

        assertEq(
            markets.positionView(mid, BOB, 0, 0).P,
            PP - H,
            "a partial exit of a large position must not fail permanently on an intermediate overflow (WP Ch.2)"
        );
    }
}

// ══════════════════════════════════════════════════════════════════════════════
// `minNet` is the only self-protection the user has
// ══════════════════════════════════════════════════════════════════════════════
//
// Within one block the exit spread can be pushed to 23x, and transaction ordering is up to the block producer.
// `if (minNet != 0 && r.net < minNet) revert NetBelowMin(r.net, minNet)` is the only thing in the whole set of
// contracts that stops this.
//
// Flipping the check to `r.net > minNet` inverts the protection on the spot: normal exits are blocked, and the low
// net proceeds of a sandwiched exit get through.
//
// ── Sandwich fixture ──
// Clean market: BOB puts 100e18 on option 0, CAROL 300e18+1207 on option 1 → net proceeds of a full exit 13.695…e18.
// In the same block, the attacker MALLORY first dumps 8100e18 on the other side (option 1), raising B = M − W; the
// exit penalty closed form `B·ln(M/(M−h))` (WP Ch.1, "1.2 Early Exit and Penalty Pricing") jumps with it, and the
// net proceeds of the same exit fall to 0.5905…e18.
//   23.19x.
// The victim sets `minNet = 13695378264465721252` from the pre-sandwich quote, and the whole call must revert.
contract MarketsMinNetSandwichTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B); // the victim
    address constant CAROL = address(0xCA401); // an ordinary user on the other side
    address constant MALLORY = address(0x4A110); // the sandwich's front-run leg

    uint256 constant T0 = 1_700_000_000;
    uint256 constant WAD = 1e18;

    // ───── Fixture inputs (all chosen by this test) ─────
    uint256 constant BUY_BOB = 100e18;
    uint256 constant BUY_CAROL = 300_000_000_000_000_001_207; // carries a 1207 wei remainder
    uint256 constant ATTACK = 8_100e18; // what MALLORY dumps on the other side in the same block
    uint256 constant H = 100e18; // BOB exits his whole position
    uint256 constant RES_MULT = 10; // WP Ch.6: 10x the USDC-equivalent value

    uint256 constant M_CLEAN = 400_000_000_000_000_001_207; // M before the sandwich
    uint256 constant M_SANDWICHED = 8_500_000_000_000_000_001_207; // M after the sandwich
    uint256 constant B_SANDWICHED = 8_400_000_000_000_000_001_207; // B = M − W after the sandwich

    // ══════════════════════════════════════════════════════════════════
    // Expected values: the WP Ch.1 closed form, computed offline step by step (#6 / #7 / #8)
    // ══════════════════════════════════════════════════════════════════
    //
    //   #6 ratio = ⌈M·1e18/(M − h)⌉   #7 ln = lnWad(ratio) + EPS_LN   #8 pen = ⌈B·ln/1e18⌉
    //
    // Before the sandwich (M = 400000000000000001207, B = 300000000000000001207, h = 100e18):
    //   ratio = 1333333333333333332, ln = 287682072451780928 (= lnWad 287682072451780926 + 2)
    //   pen   = 86304621735534278748      net = 13695378264465721252
    //   (Identical digit for digit to the three constants in `test/integration/MarketsExitCash.t.sol`; that file also
    //    computes, with 80-digit decimal, the true-value band of the closed form for this pen,
    //    [86304621735534278278, 86304621735534278878], which is not repeated here.)
    //
    // After the sandwich (M = 8500000000000000001207, B = 8400000000000000001207, h = 100e18):
    //   ratio = 1011904761904761905
    //   ln    = 11834457647002841 (= lnWad 11834457647002839 + 2)
    //   pen   = 99409444234823864415      net = 590555765176135585
    //   True-value band of the closed form (80-digit decimal, offline): [99409444234823851929, 99409444234823868729];
    //   `pen` lies inside it and away from both ends (12486 wei above the lower end, 4314 wei below the upper end).
    //   Both ⌈⌉ are live: `B·ln mod 1e18 = 284190379932429087`,
    //   `M·1e18 mod (M − h) = 6385630952380952381872`.
    uint256 constant NET_CLEAN = 13_695_378_264_465_721_252;
    uint256 constant LN_SANDWICHED = 11_834_457_647_002_841;
    uint256 constant PEN_SANDWICHED = 99_409_444_234_823_864_415;
    uint256 constant NET_SANDWICHED = 590_555_765_176_135_585;
    uint256 constant PEN_SW_LO = 99_409_444_234_823_851_929;
    uint256 constant PEN_SW_HI = 99_409_444_234_823_868_729;

    /// The floor the victim sets from the pre-sandwich quote: not a single wei less
    uint256 constant MIN_NET = NET_CLEAN;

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
        fund(MALLORY);

        START = uint40(T0);
        END = uint40(T0 + 365 days);
        mid = createMarket(CREATOR, 0, START, END, 3);

        vm.prank(BOB);
        markets.buyIn(mid, 0, BUY_BOB, address(0), PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(mid, 1, BUY_CAROL, address(0), PayIn.STABLE);

        // Wait a few days before exiting so T / G are really moving; otherwise the file only covers the degenerate
        // path of exiting in the same block as the buy-in
        vm.warp(T0 + 5 days);
    }

    /// The sandwich's front-run leg: in the same block, dump funds on the other side to raise B = M − W.
    /// No warp: this is exactly "same block, ordering up to the block producer".
    function _sandwich() internal {
        vm.prank(MALLORY);
        markets.buyIn(mid, 1, ATTACK, address(0), PayIn.STABLE);
    }

    /// Exits but swallows the revert: when `minNet` blocks the exit the whole call reverts, and a direct call would
    /// only fail as a failed call, which is a revert and does not count as catching the defect. The state is read
    /// afterwards.
    /// The return value is not asserted: "should have been blocked but was not" is caught separately, with the
    /// parameterized custom error, by `test_sandwiched_exit_reverts_with_NetBelowMin_and_its_two_numbers`.
    function _rawExit(uint256 h, uint256 minNet_) internal returns (bool ok) {
        vm.prank(BOB);
        (ok,) = address(markets)
            .call(abi.encodeCall(Markets.exit, (mid, uint8(0), uint32(0), h, minNet_, PayOut(false, false))));
    }

    // ───────────── Preconditions: only show the fixture is not degenerate ─────────────

    /// After the sandwich, the three pricing inputs are the numbers the constants assume
    /// (B = M − W, WP Ch.1, "1.2 Early Exit and Penalty Pricing").
    function test_premise_the_sandwich_moves_the_pricing_inputs() public {
        _sandwich();
        assertEq(markets.marketView(mid).totalPrincipal, M_SANDWICHED, "precondition: sandwiched M = 8500e18 + 1207");
        assertEq(markets.optionView(mid, 0).W, BUY_BOB, "precondition: W on the victim's side is untouched");
        assertEq(M_SANDWICHED - BUY_BOB, B_SANDWICHED, unicode"precondition: B after the sandwich = M − W (WP Ch.1)");
        assertEq(M_CLEAN + ATTACK, M_SANDWICHED, "precondition: the increase in M is exactly the attacker's buy-in");
    }

    /// The expected constants lie inside the true-value band of the WP Ch.1 closed form (EPS_LN only lets pen lie
    /// between ⌈true value⌉ and ⌈true value + B·EPS_LN/1e18⌉), both ⌈⌉ are live, `pen < h` (not capped by min), and
    /// the net proceeds are nonzero.
    function test_premise_sandwiched_penalty_sits_inside_the_whitepaper_band() public pure {
        assertGe(PEN_SANDWICHED, PEN_SW_LO, unicode"precondition: penalty not below the ⌈true value⌉ (WP Ch.1)");
        assertLe(PEN_SANDWICHED, PEN_SW_HI, "precondition: penalty not beyond the far end EPS_LN allows");
        assertTrue((B_SANDWICHED * LN_SANDWICHED) % WAD != 0, unicode"precondition: #8's ⌈⌉ is live");
        assertTrue((M_SANDWICHED * WAD) % (M_SANDWICHED - H) != 0, unicode"precondition: #6's ⌈⌉ is live");
        assertEq(NET_SANDWICHED + PEN_SANDWICHED, H, "precondition: net + pen == h, the two constants agree");
    }

    /// Magnitude: a 23x exit spread within one block. This is what the whole fixture is about: if the spread were
    /// only a few percent, it would hardly matter whether `minNet` blocks or not, and `NetBelowMin` would not be
    /// worth testing.
    function test_premise_same_block_spread_is_the_expected_order_of_magnitude() public pure {
        assertTrue(
            NET_SANDWICHED != 0,
            "precondition: sandwiched net is nonzero (else indistinguishable from the penalty capped at h)"
        );
        assertTrue(
            NET_SANDWICHED < MIN_NET,
            "precondition: sandwiched net is really below the user's floor, so the check must fire"
        );
        assertGe(NET_CLEAN, 20 * NET_SANDWICHED, "precondition: same-block spread is at least 20x (measured: 23x)");
    }

    // ───────────── Tests that catch the defect: one assertion each ─────────────

    /// (1) The check must fire, with the parameterized `NetBelowMin(net, minNet)`.
    ///
    /// Both parameters are offline constants: `net` from the WP Ch.1 closed form, `minNet` the number the victim chose.
    /// A bare `vm.expectRevert()` does not count as catching the defect, so the full ABI encoding is required.
    /// With `r.net > minNet` the condition is always false on these inputs: the exit is not blocked and this test
    /// fails.
    function test_sandwiched_exit_reverts_with_NetBelowMin_and_its_two_numbers() public {
        _sandwich();

        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(NetBelowMin.selector, NET_SANDWICHED, MIN_NET));
        markets.exit(mid, 0, 0, H, MIN_NET, PayOut(false, false));
    }

    /// (2) The blocked call must leave no trace: position principal.
    /// With the check inverted the exit goes through and `pos[k].P` drops to zero (full exit); the value assertion
    /// fails.
    function test_blocked_exit_leaves_the_position_untouched() public {
        _sandwich();

        _rawExit(H, MIN_NET); // the revert itself is checked by (1); this test only measures state

        assertEq(
            markets.positionView(mid, BOB, 0, 0).P,
            BUY_BOB,
            "blocked by minNet: position principal unchanged to the wei"
        );
    }

    /// (3) The penalty pool must not grow. With the check inverted the exit goes through and `penaltyPool` gains
    /// 99.409…e18. The expected 0 is a fixture fact (no earlier exit in this market), not taken from the
    /// implementation.
    function test_blocked_exit_does_not_grow_the_penalty_pool() public {
        _sandwich();

        _rawExit(H, MIN_NET);

        assertEq(markets.marketView(mid).penaltyPool, 0, "blocked by minNet: penalty pool unchanged to the wei");
    }

    /// (4) The $UNRIG reservation must not move. Expected value from WP Ch.6, "Total Supply and Issuance":
    /// `reserved = 10 × sum of the three principals` (in a DAI-denominated market the USDC-equivalent value is the
    /// principal), not read from the implementation.
    /// With the check inverted the exit goes through and the `released` share is deducted from `m.reserved`; this
    /// test fails.
    function test_blocked_exit_does_not_move_the_unrig_reserve() public {
        _sandwich();

        _rawExit(H, MIN_NET);

        assertEq(
            markets.marketView(mid).reserved,
            RES_MULT * M_SANDWICHED,
            "blocked by minNet: reserved quota unchanged to the wei (WP Ch.6)"
        );
    }

    /// (5) Reverse case: on a clean market the check must not block a legitimate exit.
    ///
    /// Without the sandwich the net proceeds are `NET_CLEAN`; the user sets `minNet = NET_CLEAN − 1` (1 wei below
    /// the actual amount). The check is `net < minNet`, so this exit must go through.
    /// With the inverted check `net > minNet`, the condition holds and a normal exit is blocked: after the exit
    /// `pos[k].P` is still `100e18` instead of 0, and the value assertion fails.
    function test_clean_exit_just_above_the_floor_is_not_blocked() public {
        _rawExit(H, NET_CLEAN - 1);

        assertEq(
            markets.positionView(mid, BOB, 0, 0).P,
            0,
            "net above the floor must not be blocked (minNet only blocks net below it)"
        );
    }
}

/// `QuoteCode` values, pinned as literals.
///
/// Why a dedicated test: the compiler says nothing about the values. `_BuildCheckTypes.t10` references each enum's
/// last member by name only, and `t11`'s `QuoteCode.MARKET_ENDED` also checks only the symbol, not its value; both
/// return plain `uint8` externally, so the ABI is unchanged and a shifted value is invisible from outside.
///
/// Every value is pinned, so a member inserted in the middle and a member removed both make this fail, not just
/// one of the two.
contract QuoteCodePositionsTest is TestBase {
    function test_quoteCode_positions_are_pinned() public pure {
        assertEq(uint256(uint8(QuoteCode.OK)), 0, "OK = 0");
        assertEq(uint256(uint8(QuoteCode.MARKET_NOT_FOUND)), 1, "MARKET_NOT_FOUND = 1");
        assertEq(uint256(uint8(QuoteCode.NOT_ACTIVE)), 2, "NOT_ACTIVE = 2");
        assertEq(uint256(uint8(QuoteCode.INVALID_OPTION)), 3, "INVALID_OPTION = 3");
        assertEq(uint256(uint8(QuoteCode.ZERO_AMOUNT)), 4, "ZERO_AMOUNT = 4");
        assertEq(uint256(uint8(QuoteCode.CAPACITY)), 5, "CAPACITY = 5");
        assertEq(uint256(uint8(QuoteCode.NO_POSITION)), 6, "NO_POSITION = 6");
        assertEq(uint256(uint8(QuoteCode.EXCEEDS_POSITION)), 7, "EXCEEDS_POSITION = 7");
        assertEq(uint256(uint8(QuoteCode.MARKET_ENDED)), 8, "MARKET_ENDED = 8");
    }
}
