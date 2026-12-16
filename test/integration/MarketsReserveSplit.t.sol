// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Fixture} from "../base/Fixture.sol";
import {MAdminStub, MOracleStub, MOutcomeStub} from "../mocks/MarketsStubs.sol";
import {Markets} from "../../src/Markets.sol";
import {Converter} from "../../src/Converter.sol";
import {Token} from "../../src/Token.sol";
import {EarlyRewards} from "../../src/EarlyRewards.sol";
import {PayIn, PayOut, Record} from "../../src/interfaces/UnrigTypes.sol";
import {MarketInfo, PositionInfo} from "../../src/interfaces/LensTypes.sol";

/// # Three-way split of the $UNRIG reservation: `keep : penR : released`
///
/// WP Ch.6, "Total Supply and Issuance": each buy-in reserves $UNRIG minting quota at 10x its USDC-equivalent value;
/// on exit, the reservation for the net proceeds is released and the reservation for the penalty stays in the market.
/// As three formulas:
/// ```
///   keep     = ⌊res·(pp − h) / pp⌋      // stays with this position key
///   penR     = ⌊res·penalty / pp⌋       // penalty reservation, goes into this market with the penalty
///   released = res − keep − penR        // returned to the global available quota
/// ```
/// The three land in three distinct storage slots:
/// `pos[k].res = r.keep`, `m.penaltyReserved += r.penR`, `m.reserved −= r.released`,
/// plus `TOKEN.release(r.released)`, the only path by which the global available quota goes back up.
/// Conservation: `keep + penR + released == res`.
///
/// ## Why this file
/// If `ExitMath.exitStep` computed `r.released = x.res − keep` instead of `r.released = x.res − keep − penR`, the
/// same penalty reservation would both stay in `m.penaltyReserved` and be returned to the global available quota by
/// `release`, so the global $UNRIG available quota gains a copy out of nothing. The quota is the only gate on minting:
/// this is direct over-issuance, repeated on every exit, with no upper bound on the total.
///
/// ## Approach
/// Every expected value is computed from the three formulas above, never taken from the implementation. Of the four
/// inputs:
///   · `res`: 10x the USDC-equivalent value (WP Ch.6). This file uses a DAI-denominated market (`_usd` is the
///     identity), so `res = 10·BUY_A`, a number the test chooses;
///   · `pp`, `h`: numbers the test chooses;
///   · `penalty`: the closed form contains `ln`, so the test cannot recompute it to the wei. But it is not part of
///     the split under test: it lands in `m.penaltyPool` (`m.penaltyPool += r.penalty`), separate from the three
///     slots of `keep / penR / released`. This file treats it as an observed input and feeds it into
///     `penR = ⌊res·penalty/pp⌋` and `released = res − keep − penR`; the divisions themselves are done by the test,
///     so this is not "read path A == read path B".
/// Product sizes: `res·pp < 4e21·4e20 = 1.6e42`, `res·penalty < 4e21·1.5e20 = 6e41`, far below 2²⁵⁶, so plain
/// `*` / `/` (integer division is ⌊⌋) is enough; no 512-bit arithmetic is needed.
///
/// ## Non-degeneracy
/// The tests deliberately use a partial exit so that `keep`, `penR` and `released` are all nonzero. On a full exit
/// (`h = pp`) `keep = 0`, and a test could not tell "keep computed wrong" from "keep should be 0".
/// The dedicated full-exit test is `test_full_exit_global_quota_equals_res_minus_penR`.
///
/// ## Two markets
/// · MID (DAI-denominated): RS1 to RS6, the split lands in three distinct storage slots, each checked against its
///   expected value. On this leg `res = 10·pp` always divides exactly, so it cannot detect the rounding direction
///   hard-coded in the `keep` and `penR` formulas.
/// · MID2 (ETH-denominated, price with a 7 wei remainder): RS8 to RS12. `res` is not a whole multiple of `pp`, so
///   `⌊⌋` is really exercised; a defect such as rounding `mulDiv` up (`mulDivUp`) only fails on this leg.
/// · RS7 covers the quote on its own (`reserveRequested` in `quoteBuyIn`): the quote and the execution path are
///   separate code, and both must apply the 10x rule of WP Ch.6.
///
/// ## One assertion per test
/// Each test has at most one value assertion; the `precondition: ...` assertions before it only show the fixture is
/// not degenerate and do not catch the defect themselves. In particular, preconditions are always computed from the
/// three formulas, never from implementation output: if a precondition used `s.keepActual`, an implementation that
/// sets `r.keep` to 0 would fail the precondition first and the conservation assertion would never run, so the test
/// would fail for the wrong reason.
contract MarketsReserveSplitTest is TestBase, Fixture {
    MAdminStub admin;
    MOracleStub oracle;
    MOutcomeStub outcomeS;
    Token unrig;
    Converter conv;
    Markets markets;

    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant FUND = address(0xEA41);
    address constant TREASURY0 = address(0x7A5E);
    address constant STAKING_DUMMY = address(0x57A6);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant MID = 1;

    /// BOB's principal on option 0; this is `pp`
    uint256 constant BUY_A = 400e18;
    /// CAROL's principal on option 1; at exit `B = M − W_0` is exactly this
    /// (WP Ch.1, "1.2 Early Exit and Penalty Pricing")
    uint256 constant BUY_B = 1_000e18;
    /// Partial exit amount: `0 < H < BUY_A`, so that `keep ≠ 0`
    uint256 constant H = 150e18;
    /// 10x the USDC-equivalent value (WP Ch.6, "Total Supply and Issuance"); in a DAI-denominated market the
    /// USDC-equivalent value == principal
    uint256 constant RES_MULT = 10;

    // ───── Second market, ETH-denominated (opens up the ⌊⌋ dimension) ─────
    //
    // In the DAI market `res = 10·_usd(0, amount) = 10·pp`, so
    //   `keep = ⌊res·(pp−h)/pp⌋ = 10·(pp−h)`, `penR = ⌊res·penalty/pp⌋ = 10·penalty`
    // always divide exactly: in that fixture the hard-coded round-down equals exact division, and rounding `mulDiv`
    // up (`mulDivUp`) would make no difference.
    // On the ETH leg `res = 10·ethUsdValue(amount)` is not a whole multiple of `pp`, so ⌊⌋ is really exercised.
    // The price deliberately carries a 7 wei remainder and the exit amount a 1207 wei remainder, so the remainders
    // are nonzero:
    //   `res % pp = 28000`, `res·(pp−h) % pp ≠ 0`, `res·penalty % pp ≠ 0`
    // (`test_premise_the_two_floors_are_live` asserts that they are nonzero).
    uint256 constant MID2 = 2;
    uint256 constant PRICE_E = 3000e18 + 7; // price: 3000.000000000000000007 USD/ETH
    uint256 constant BUY_A_E = 400e18; // BOB's ETH principal on option 0; this is pp
    uint256 constant BUY_B_E = 1_000e18; // CAROL's ETH principal on option 1
    uint256 constant H_E = 137e18 + 1207; // partial exit amount, with an odd remainder

    uint40 START;
    uint40 END;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployFixture();

        admin = new MAdminStub();
        oracle = new MOracleStub();
        outcomeS = new MOutcomeStub();

        // Deployment order: EarlyRewards(n) → unrig(n+1) → conv(n+2) → markets(n+3)
        address predTok = computeCreateAddress(address(this), nonceHint() + 1);
        address predicted = computeCreateAddress(address(this), nonceHint() + 3);
        address er = address(new EarlyRewards(predTok));
        unrig = new Token(address(this), FUND, er, predicted);
        assertEq(address(unrig), predTok, "predicted token");
        conv = new Converter(address(usdc), address(stable), address(weth), address(psm), predicted, STAKING_DUMMY);
        markets = new Markets(
            address(admin),
            address(this), // FACTORY
            address(this), // SETTLEMENT
            address(this), // CLAIMS
            address(outcomeS),
            address(unrig),
            address(oracle),
            STAKING_DUMMY,
            address(conv),
            address(stable),
            address(weth),
            true
        );
        assertEq(address(markets), predicted, "predicted markets");

        START = uint40(T0);
        END = uint40(T0 + 30 days);
        _prep(CREATOR);
        _prep(BOB);
        _prep(CAROL);
        _prep(address(this));

        Record memory r;
        r.creator = CREATOR;
        r.assetIdx = 0; // DAI-denominated: `_usd` is the identity, so `res` is 10x the principal
        r.startTime = START;
        r.endTime = END;
        r.n = 4;
        r.textHash = keccak256("rs");
        r.textLength = 1;
        r.chunks = new address[](0);
        assertEq(markets.registerMarket(r, PayIn.STABLE), MID, "mid");

        vm.warp(T0 + 1 hours);
        vm.prank(BOB);
        markets.buyIn(MID, 0, BUY_A, address(0), PayIn.STABLE);
        vm.warp(T0 + 2 hours);
        vm.prank(CAROL);
        markets.buyIn(MID, 1, BUY_B, address(0), PayIn.STABLE);

        // ── Second market: ETH-denominated, price with a remainder → `res` is not a whole multiple of `pp` ──
        oracle.setPrice(PRICE_E);
        Record memory r2;
        r2.creator = CREATOR;
        r2.assetIdx = 1;
        r2.startTime = START;
        r2.endTime = END;
        r2.n = 4;
        r2.textHash = keccak256("rs-eth");
        r2.textLength = 1;
        r2.chunks = new address[](0);
        assertEq(markets.registerMarket(r2, PayIn.STABLE), MID2, "mid2");

        vm.deal(BOB, 10_000 ether);
        vm.deal(CAROL, 10_000 ether);
        vm.warp(T0 + 3 hours);
        vm.prank(BOB);
        markets.buyIn{value: BUY_A_E}(MID2, 0, BUY_A_E, address(0), PayIn.ETH);
        vm.prank(CAROL);
        markets.buyIn{value: BUY_B_E}(MID2, 1, BUY_B_E, address(0), PayIn.ETH);

        vm.warp(T0 + 4 hours);
    }

    function _prep(address who) internal {
        stable.mint(who, 10_000_000e18);
        vm.startPrank(who);
        stable.approve(address(conv), type(uint256).max);
        vm.stopPrank();
    }

    // ═════════════ Observation and computed expected values ═════════════

    /// Values observed across one exit: three distinct storage slots plus the global quota.
    /// Packed into a struct because spreading them over local variables hits the legacy codegen's 16-slot stack
    /// limit (`Stack too deep`).
    struct Split {
        uint256 res; // pos[k].res before the exit
        uint256 pp; // pos[k].P before the exit
        uint256 keepActual; // pos[k].res after the exit
        uint256 penRActual; // increase in m.penaltyReserved
        uint256 relReserved; // decrease in m.reserved
        uint256 relGlobal; // increase in Token.available() (the point of this file)
        uint256 penalty; // increase in m.penaltyPool (separate field, an input to the formulas)
    }

    function _exitAndObserve(uint256 h) internal returns (Split memory) {
        return _exitAndObserveOn(MID, h);
    }

    function _exitAndObserveOn(uint256 mid_, uint256 h) internal returns (Split memory s) {
        PositionInfo memory p0 = markets.positionView(mid_, BOB, 0, 0);
        MarketInfo memory m0 = markets.marketView(mid_);
        uint256 avail0 = unrig.available();
        s.res = p0.res;
        s.pp = p0.P;

        vm.prank(BOB);
        markets.exit(mid_, 0, 0, h, 0, PayOut(false, false));

        PositionInfo memory p1 = markets.positionView(mid_, BOB, 0, 0);
        MarketInfo memory m1 = markets.marketView(mid_);
        s.keepActual = p1.res;
        s.penRActual = m1.penaltyReserved - m0.penaltyReserved;
        s.relReserved = m0.reserved - m1.reserved;
        s.relGlobal = unrig.available() - avail0;
        s.penalty = m1.penaltyPool - m0.penaltyPool;
    }

    /// Everything computed from the three formulas, nothing taken from the implementation. Source: WP Ch.6,
    /// "Total Supply and Issuance".
    ///   `keep = ⌊res·(pp − h)/pp⌋`, `penR = ⌊res·penalty/pp⌋`, `released = res − keep − penR`.
    /// `res` and `pp` are fixed by this test (10x per WP Ch.6); `penalty` is the increase in the separate field
    /// `m.penaltyPool`.
    function _spec(uint256 h, uint256 penalty)
        internal
        pure
        returns (uint256 keepExp, uint256 penRExp, uint256 relExp)
    {
        uint256 res = RES_MULT * BUY_A; // WP Ch.6: 10x the USDC-equivalent value
        uint256 pp = BUY_A;
        keepExp = (res * (pp - h)) / pp;
        penRExp = (res * penalty) / pp;
        relExp = res - keepExp - penRExp;
    }

    /// Preconditions that the fixture is not degenerate: the two test-side inputs of the formulas are the values set
    /// by WP Ch.6 and this test, and `penalty` is nonzero (`B = M − W > 0`, WP Ch.1; with `penalty == 0`, `penR` is
    /// always 0 and the test is degenerate).
    function _preconditions(Split memory s, uint256 h) internal pure {
        assertEq(
            s.res, RES_MULT * BUY_A, "precondition: reservation = 10x the USDC-equivalent value (WP Ch.6), not capped"
        );
        assertEq(s.pp, BUY_A, "precondition: this position key's principal is pp");
        assertTrue(s.penalty != 0, unicode"precondition: penalty nonzero (B = M − W > 0), else penR is always 0");
        assertTrue(s.penalty < h, "precondition: penalty not capped at h by min, net proceeds nonzero");
    }

    // ═════════════ RS1 | keep ═════════════

    /// `keep = ⌊res·(pp − h)/pp⌋`, stored in `pos[k].res`.
    function test_keep_equals_spec() public {
        Split memory s = _exitAndObserve(H);
        _preconditions(s, H);
        (uint256 keepExp,,) = _spec(H, s.penalty);
        assertTrue(keepExp != 0, "precondition: partial exit, expected keep nonzero (always 0 on a full exit)");

        assertEq(s.keepActual, keepExp, unicode"keep = ⌊res·(pp − h)/pp⌋");
    }

    // ═════════════ RS2 | penR ═════════════

    /// `penR = ⌊res·penalty/pp⌋`, stored in `m.penaltyReserved`.
    /// This is the WP Ch.6 rule that the reservation for the penalty stays in the market.
    function test_penR_equals_spec() public {
        Split memory s = _exitAndObserve(H);
        _preconditions(s, H);
        (, uint256 penRExp,) = _spec(H, s.penalty);
        assertTrue(penRExp != 0, "precondition: expected penR nonzero, else a missing penR goes unnoticed");

        assertEq(s.penRActual, penRExp, unicode"penR = ⌊res·penalty/pp⌋");
    }

    // ═════════════ RS3 | released, on the market's books ═════════════

    /// `released = res − keep − penR`, `m.reserved −= r.released`.
    function test_released_market_reserved_equals_spec() public {
        Split memory s = _exitAndObserve(H);
        _preconditions(s, H);
        (,, uint256 relExp) = _spec(H, s.penalty);
        assertTrue(relExp != 0, "precondition: expected released nonzero");

        assertEq(s.relReserved, relExp, unicode"decrease in m.reserved = res − keep − penR");
    }

    // ═════════════ RS4 | released, on the global quota (the point of this file) ═════════════

    /// `r.released > 0 → TOKEN.release(r.released)`.
    /// WP Ch.6, "Total Supply and Issuance": on exit, the reservation for the net proceeds is released. Only the net
    /// proceeds share may go back to the global available quota; the penalty share must stay in the market and must
    /// not also be returned.
    ///
    /// The quota is the only gate on minting (`Token.reserve` is capped at `available()`), so this test measures real
    /// value: computing `released` as `res − keep` (missing the `− penR`) leaves the same reservation in
    /// `m.penaltyReserved` and also returns it to the global available quota, which is direct over-issuance.
    function test_released_global_quota_equals_spec() public {
        Split memory s = _exitAndObserve(H);
        _preconditions(s, H);
        (,, uint256 relExp) = _spec(H, s.penalty);
        assertTrue(relExp != 0, "precondition: expected released nonzero");

        assertEq(
            s.relGlobal,
            relExp,
            unicode"global available quota increase = res − keep − penR (WP Ch.6: only the net share returns)"
        );
    }

    // ═════════════ RS5 | Conservation: the three shares add up to exactly the reservation ═════════════

    /// `keep + penR + released == res`.
    /// Each addend comes from a distinct storage slot (`pos[k].res`, `m.penaltyReserved`, `Token.available()`);
    /// if any of them takes an extra share, this does not add up.
    function test_conservation_keep_penR_released_equals_res() public {
        Split memory s = _exitAndObserve(H);
        _preconditions(s, H);
        // The precondition is computed from the formulas, not from `s.keepActual` / `s.penRActual` (implementation
        // output). Otherwise a defect such as setting r.keep to 0 would fail this line first, the conservation
        // assertion would never run, and the test would fail for the wrong reason.
        (uint256 keepExp, uint256 penRExp,) = _spec(H, s.penalty);
        assertTrue(keepExp != 0 && penRExp != 0, "precondition: per the formulas, no expected share is empty");

        assertEq(s.keepActual + s.penRActual + s.relGlobal, s.res, "keep + penR + released == res");
    }

    // ═════════════ RS6 | Full exit: keep = 0, and still only the net proceeds share is returned ═════════════

    /// On a full exit (`h = pp`), `keep = 0` and `released = res − penR`: the whole reservation is split between
    /// "stays in the market" and "returned to the global quota", and must not be recorded on both sides.
    function test_full_exit_global_quota_equals_res_minus_penR() public {
        Split memory s = _exitAndObserve(BUY_A);
        _preconditions(s, BUY_A);
        assertEq(s.keepActual, 0, "precondition: full exit, keep drops to zero");
        (,, uint256 relExp) = _spec(BUY_A, s.penalty);
        assertTrue(relExp != 0 && relExp < s.res, "precondition: 0 < released < res");

        assertEq(s.relGlobal, relExp, unicode"full exit: the global quota rises only by res − penR");
    }

    // ═════════════ RS7 | 10x in the quote (WP Ch.6) ═════════════

    /// WP Ch.6, "Total Supply and Issuance": each buy-in reserves $UNRIG minting quota at 10x its USDC-equivalent
    /// value. Quote == execution: the `reserveRequested` reported by `quoteBuyIn` must use the same 10x rule as the
    /// execution path.
    ///
    /// Why this test exists: the precondition in `_preconditions` reads the `pos[k].res` stored by the execution path,
    /// so if only the quote (`Markets.quoteBuyIn`) were changed to `20 ×`, none of the other tests would notice.
    /// The expected value `10 × BUY_A` is the whitepaper's 10x applied to a principal this test chooses, not taken
    /// from the implementation.
    function test_quote_reserve_is_ten_times_the_usd_value() public view {
        (uint8 code,, uint256 req) = markets.quoteBuyIn(MID, 2, BUY_A);
        assertEq(uint256(code), 0, "precondition: quote gate is open, else the other two values are 0");

        assertEq(req, RES_MULT * BUY_A, "WP Ch.6: quoted reservation = 10x the USDC-equivalent value");
    }

    // ═════════════ ETH leg: opening up the ⌊⌋ dimension ═════════════

    /// The two test-side inputs of the formulas on the ETH leg, both computed from WP Ch.6 and the price this test
    /// sets:
    ///   `res = 10 · ethUsdValue(BUY_A_E) = 10 · ⌊BUY_A_E · PRICE_E / 1e18⌋`, `pp = BUY_A_E`.
    function _resE() internal pure returns (uint256) {
        return RES_MULT * ((BUY_A_E * PRICE_E) / 1e18);
    }

    function _specE(uint256 h, uint256 penalty)
        internal
        pure
        returns (uint256 keepExp, uint256 penRExp, uint256 relExp)
    {
        uint256 res = _resE();
        uint256 pp = BUY_A_E;
        keepExp = (res * (pp - h)) / pp; // ⌊⌋
        penRExp = (res * penalty) / pp; // ⌊⌋
        relExp = res - keepExp - penRExp;
    }

    function _preconditionsE(Split memory s, uint256 h) internal pure {
        assertEq(s.res, _resE(), "precondition: ETH-leg reservation = 10x USDC value (WP Ch.6), not capped");
        assertEq(s.pp, BUY_A_E, "precondition: this position key's principal is pp");
        assertTrue(s.penalty != 0, "precondition: penalty nonzero, else penR is always 0");
        assertTrue(s.penalty < h, "precondition: penalty not capped at h by min");
    }

    // ═════════════ RS8 | Precondition: both ⌊⌋ are really exercised ═════════════

    /// Not a test that catches a defect itself; it is the non-degeneracy precondition RS9 / RS10 rely on.
    /// It shows that on this ETH fixture neither `res·(pp−h)` nor `res·penalty` is divisible by `pp`, so a
    /// hard-coded round-down and round-up give different numbers.
    /// If someone later changes the price or the exit amount to round numbers, this test fails first, instead of
    /// that dimension silently switching off.
    function test_premise_the_two_floors_are_live() public {
        Split memory s = _exitAndObserveOn(MID2, H_E);
        _preconditionsE(s, H_E);
        assertTrue((s.res * (BUY_A_E - H_E)) % BUY_A_E != 0, unicode"precondition: keep's ⌊⌋ is live");
        assertTrue((s.res * s.penalty) % BUY_A_E != 0, unicode"precondition: penR's ⌊⌋ is live");
    }

    // ═════════════ RS9 | Rounding direction of keep ═════════════

    /// `keep = ⌊res·(pp − h)/pp⌋`: rounds down.
    /// On the DAI leg this always divides exactly and cannot reveal the direction. On the ETH leg, rounding up would
    /// leave 1 extra wei of reservation on the position key; that wei is neither in the penalty reservation nor
    /// returned to the global quota, and conservation breaks on the spot.
    function test_keep_rounds_down_on_the_eth_leg() public {
        Split memory s = _exitAndObserveOn(MID2, H_E);
        _preconditionsE(s, H_E);
        (uint256 keepExp,,) = _specE(H_E, s.penalty);
        assertTrue(keepExp != 0, "precondition: partial exit, expected keep nonzero");

        assertEq(s.keepActual, keepExp, unicode"keep = ⌊res·(pp − h)/pp⌋, rounded down");
    }

    // ═════════════ RS10 | Rounding direction of penR ═════════════

    /// `penR = ⌊res·penalty/pp⌋`: rounds down. Rounding up would leave 1 extra wei in the penalty reservation, which
    /// also breaks conservation; the quota is the only gate on minting, so one wei more kept is one wei less returned.
    function test_penR_rounds_down_on_the_eth_leg() public {
        Split memory s = _exitAndObserveOn(MID2, H_E);
        _preconditionsE(s, H_E);
        (, uint256 penRExp,) = _specE(H_E, s.penalty);
        assertTrue(penRExp != 0, "precondition: expected penR nonzero");

        assertEq(s.penRActual, penRExp, unicode"penR = ⌊res·penalty/pp⌋, rounded down");
    }

    // ═════════════ RS11 | Conservation on the ETH leg ═════════════

    /// Same as RS5, but the three addends carry remainders: `keep + penR + released == res` to the wei.
    /// A reversed rounding direction anywhere, or any share counted twice, breaks this immediately.
    function test_conservation_holds_on_the_eth_leg() public {
        Split memory s = _exitAndObserveOn(MID2, H_E);
        _preconditionsE(s, H_E);
        (uint256 keepExp, uint256 penRExp,) = _specE(H_E, s.penalty);
        assertTrue(keepExp != 0 && penRExp != 0, "precondition: expected keep and penR nonzero");

        assertEq(
            s.keepActual + s.penRActual + s.relGlobal, s.res, "keep + penR + released == res, to the wei on the ETH leg"
        );
    }

    // ═════════════ RS12 | 10x on the execution path (WP Ch.6) ═════════════

    /// RS7 covers the quote; this test covers execution (`req = 10 * _usd(assetIdx, amount)` in `Markets.buyIn`).
    /// On the ETH leg both the `10 ×` and the `_usd` conversion are computed into the expected value, so changing
    /// the factor to `20 ×` or swapping the two branches of `_usd` both make this fail.
    function test_stored_reserve_is_ten_times_the_usd_value_on_the_eth_leg() public view {
        assertTrue(_resE() != RES_MULT * BUY_A_E, "precondition: ETH-leg USD value != principal, branches differ");

        assertEq(
            markets.positionView(MID2, BOB, 0, 0).res,
            _resE(),
            "WP Ch.6: buy-in reserves 10x the USDC-equivalent value (ETH leg converts via the price feed)"
        );
    }
}
