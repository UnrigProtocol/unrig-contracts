// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Fixture} from "../base/Fixture.sol";
import {PriceOracle} from "../../src/PriceOracle.sol";
import {SourceStatus} from "../../src/interfaces/UnrigTypes.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {UniswapV3PoolMock} from "../mocks/UniswapV3PoolMock.sol";

/// PriceOracle. The core rule is WP Ch.6, "Total Supply and Issuance": the ETH exchange rate is the lower of the
/// two sources, and if either source is unavailable, nothing is reserved.
///
/// In the contract, "nothing is reserved" takes the form of `ethUsdValue` returning 0; the caller (Markets) then
/// reserves nothing. So the rule has two halves to check: the lower price must be taken, and a problem with
/// either source must give 0, not "the other source's price".
///
/// This file also pins the three rounding directions (all toward a lower price), the call rules (`_read`'s gas
/// floor, return length, return shape), and the constructor checks.
/// Deployment wrapper for the constructor guards: puts `new PriceOracle(...)` inside an external call.
///
/// Why it has to be done this way: with `new` directly in the test, a constructor revert bubbles all the way up
/// to the test's own frame. `vm.expectRevert` cannot catch it (the cheatcode only applies to the next CALL), and
/// when foundry sees "the test reverted while an expectation is armed" it marks the test passed: nothing after
/// that line runs, and the test checks nothing. `try new PriceOracle(...)` cannot catch it either: foundry's
/// dynamic linking rewrites `new` into the cheatcode call `vm.deployCode(...)`, whose revert does not cross a
/// normal call boundary. Only a real external call catches it, hence this wrapper.
contract PoDeployer {
    function deploy(address feed_, address pool_, address ethTok_, uint32 win_, uint256 stale_)
        external
        returns (PriceOracle)
    {
        return new PriceOracle(feed_, pool_, ethTok_, win_, stale_);
    }
}

contract PriceOracleTest is TestBase, Fixture {
    PriceOracle o;

    uint32 constant WINDOW = 1800; // 30 minutes
    uint256 constant STALE = 3600;
    uint256 constant T0 = 1_700_000_000;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployFixture(); // feed: 8 decimals, 3,000 USD; pool: USDC=token0, WETH=token1, raw average tick +196,257
        pool.increaseObservationCardinalityNext(1000);
        o = new PriceOracle(address(feed), address(pool), address(weth), WINDOW, STALE);
        _freshRound(3000e8);
        pool.setAvgTick(AVG_TICK);
    }

    /// Sets up a freshly updated, complete round
    function _freshRound(int256 answer) internal {
        feed.setRound(10, answer, block.timestamp, block.timestamp, 10);
    }

    function _uni() internal view returns (uint8 st, uint256 p) {
        (st,, p,) = o.sourceStatus();
    }

    function _cl() internal view returns (uint8 st, uint256 p) {
        (, st,, p) = o.sourceStatus();
    }

    // ===== Lower of the two sources (WP Ch.6, "Total Supply and Issuance") =====

    /// Both sources healthy: the lower price must be used, and the result == amount × lower price ÷ 1e18
    function test_takes_the_lower_of_two_sources() public {
        (uint8 su, uint256 pu) = _uni();
        assertEq(uint256(su), uint256(uint8(SourceStatus.OK)), "precondition: Uniswap source OK");
        assertTrue(pu > 0, "precondition: a price is available");

        // (1) Push Chainlink clearly below Uniswap
        _freshRound(int256(pu / 2 / 1e10)); // 8 decimals
        (uint8 sc, uint256 pc) = _cl();
        assertEq(uint256(sc), uint256(uint8(SourceStatus.OK)), "cl ok");
        assertTrue(pc < pu, "precondition: Chainlink is lower here");
        assertEq(o.ethUsdValue(1e18), pc, "lower of the two: Chainlink's");

        // (2) The other way round: lift Chainlink clearly above Uniswap
        _freshRound(int256((pu * 3) / 1e10));
        (, pc) = _cl();
        assertTrue(pc > pu, "precondition: Uniswap is lower here");
        assertEq(o.ethUsdValue(1e18), pu, "lower of the two: Uniswap's");

        // (3) Neither is zero, and the two cases gave different numbers; otherwise "take the lower" was never tested
        assertTrue(pu != pc, "the two sources' prices really differ");
    }

    /// Linear: `usd == amount × p ÷ 1e18` (p being the lower price)
    function testFuzz_scales_linearly(uint256 amount) public {
        amount = bound(amount, 1, 1e30);
        (, uint256 pu) = _uni();
        _freshRound(int256((pu * 3) / 1e10)); // make Uniswap the lower one
        assertEq(o.ethUsdValue(amount), amount * pu / 1e18, "linear in the lower price");
    }

    /// `amount == 0` returns 0 directly (no source is read)
    function test_zero_amount() public view {
        assertEq(o.ethUsdValue(0), 0, "zero amount gives 0");
    }

    /// Overflow guard: if `amount × p` would overflow, returns 0 instead of reverting
    function test_overflow_guards_to_zero() public view {
        assertEq(o.ethUsdValue(type(uint256).max), 0, "overflow gives 0, no revert");
    }

    // ===== Either source unavailable → nothing reserved, returns 0 (WP Ch.6, "Total Supply and Issuance") =====

    /// The five ways Chainlink can be unavailable, one by one: `ethUsdValue` must be 0, and `sourceStatus` must
    /// report the matching reason code (not a blanket BAD_RETURN).
    function test_chainlink_unavailable_each_reason() public {
        (, uint256 pu) = _uni();
        assertTrue(pu > 0, "precondition: the other source is healthy, so this is really 'either one unavailable'");

        // Call reverts
        feed.setReverting(true);
        _assertDead(SourceStatus.CALL_FAILED, true);
        feed.setReverting(false);

        // Wrong return length
        feed.setShortReturnWords(3);
        _assertDead(SourceStatus.BAD_RETURN, true);
        feed.setShortReturnWords(0);

        // answer ≤ 0
        _freshRound(0);
        _assertDead(SourceStatus.NON_POSITIVE, true);
        _freshRound(-1);
        _assertDead(SourceStatus.NON_POSITIVE, true);

        // updatedAt == 0: round not complete
        feed.setRound(10, 3000e8, block.timestamp, 0, 10);
        _assertDead(SourceStatus.INCOMPLETE_ROUND, true);

        // answeredInRound < roundId: answer from an earlier round
        feed.setRound(11, 3000e8, block.timestamp, block.timestamp, 10);
        _assertDead(SourceStatus.INCOMPLETE_ROUND, true);

        // updatedAt in the future
        feed.setRound(10, 3000e8, block.timestamp, block.timestamp + 1, 10);
        _assertDead(SourceStatus.BAD_RETURN, true);

        // Stale
        feed.setRound(10, 3000e8, block.timestamp, block.timestamp, 10);
        vm.warp(block.timestamp + STALE + 1);
        _assertDead(SourceStatus.STALE, true);

        // Positive control: once fixed it prices again, so none of the cases above was "never able to price anyway"
        _freshRound(3000e8);
        assertTrue(o.ethUsdValue(1e18) > 0, "positive control: prices once fixed");
    }

    /// Staleness boundary: exactly `MAX_STALENESS` still counts as fresh; one second more is stale
    function test_staleness_boundary() public {
        _freshRound(3000e8);
        uint256 upd = block.timestamp;
        vm.warp(upd + STALE);
        (uint8 sc,) = _cl();
        assertEq(uint256(sc), uint256(uint8(SourceStatus.OK)), "exactly MAX_STALENESS is still fresh");
        assertTrue(o.ethUsdValue(1e18) > 0, "still prices");

        vm.warp(upd + STALE + 1);
        (sc,) = _cl();
        assertEq(uint256(sc), uint256(uint8(SourceStatus.STALE)), "one second more is stale");
        assertEq(o.ethUsdValue(1e18), 0, "stale: nothing reserved");
    }

    /// The three ways Uniswap can be unavailable
    function test_uniswap_unavailable_each_reason() public {
        _freshRound(3000e8);
        assertTrue(o.ethUsdValue(1e18) > 0, "precondition: prices when both sources are healthy");

        pool.setReverting(true);
        _assertDead(SourceStatus.CALL_FAILED, false);
        pool.setReverting(false);

        pool.setReturnWords(4); // wrong length
        _assertDead(SourceStatus.BAD_RETURN, false);
        pool.setReturnWords(0);

        // Right length but wrong shape (the four constant words are checked): return 8 zero words
        pool.setReturnWords(8);
        _assertDead(SourceStatus.BAD_RETURN, false);
        pool.setReturnWords(0);

        // Average tick beyond ±MAX_TICK
        _setS(900_000);
        _assertDead(SourceStatus.OUT_OF_RANGE, false);

        // Positive control
        _restoreDefault();
        assertTrue(o.ethUsdValue(1e18) > 0, "positive control: prices once restored");
    }

    /// Both sources down at once: still 0 ("both down" does not bypass the check)
    function test_both_dead() public {
        feed.setReverting(true);
        pool.setReverting(true);
        assertEq(o.ethUsdValue(1e18), 0, "both down still gives 0");
        (uint8 su, uint8 sc,,) = o.sourceStatus();
        assertEq(uint256(su), uint256(uint8(SourceStatus.CALL_FAILED)), "uni");
        assertEq(uint256(sc), uint256(uint8(SourceStatus.CALL_FAILED)), "cl");
    }

    /// With one source down, the result is not the other source's price; this is where "nothing reserved" is
    /// easiest to get wrong
    function test_dead_source_does_not_fall_back_to_the_other() public {
        _freshRound(3000e8);
        (, uint256 pu) = _uni();
        (, uint256 pc) = _cl();
        assertTrue(pu > 0 && pc > 0, "precondition: each source prices on its own");

        feed.setReverting(true);
        uint256 v = o.ethUsdValue(1e18);
        assertEq(v, 0, "must not fall back to the Uniswap price");
        assertTrue(v != pu, "(the same check, stated differently)");

        feed.setReverting(false);
        pool.setReverting(true);
        v = o.ethUsdValue(1e18);
        assertEq(v, 0, "nor fall back to the Chainlink price");
        assertTrue(v != pc, "(same as above)");
    }

    // ===== Tick average rounds toward negative infinity (price errs low) =====

    /// `s = ds / w`, minus one more when `ds` is negative and not evenly divisible. The check does not depend on
    /// the implementation: take an inexact negative `ds = −(w + 1)`, whose floor is −2 and whose truncation is −1,
    /// and compare it with the case that divides exactly to −2; the two must give the same price.
    /// An implementation that truncates would match the −1 case instead, and −1 and −2 give different prices.
    function test_tick_average_rounds_toward_minus_infinity() public {
        uint256 pMinus2 = _priceAtS(-2);
        uint256 pMinus1 = _priceAtS(-1);
        assertTrue(
            pMinus1 != pMinus2, unicode"precondition: −1 and −2 price differently (else this test cannot tell)"
        );

        // ds = −(w + 1): −(w+1)/w floors to −2, truncates to −1
        _setDs(-(int256(uint256(WINDOW)) + 1));
        (uint8 st, uint256 p) = _uni();
        assertEq(uint256(st), uint256(uint8(SourceStatus.OK)), "ok");
        assertEq(p, pMinus2, "rounds toward negative infinity (not truncation)");
        assertTrue(p != pMinus1, "and differs from the truncated value");
    }

    /// No extra step on the positive side: for `ds = w + 1` floor and truncation are both 1
    function test_positive_side_is_plain_division() public {
        uint256 pPlus1 = _priceAtS(1);
        uint256 pPlus2 = _priceAtS(2);
        _setDs(int256(uint256(WINDOW)) + 1); // ds = w + 1 → floor and truncation are both 1
        (, uint256 p) = _uni();
        assertEq(p, pPlus1, "positive side is plain division (no extra minus one)");
        assertTrue(p != pPlus2, "(control: not 2)");
    }

    /// Monotone: a larger tick gives a higher price (the conversion direction is not inverted)
    function test_monotone_in_tick() public {
        uint256 pLo = _priceAtS(-100);
        uint256 pMid = _priceAtS(0);
        uint256 pHi = _priceAtS(100);
        assertTrue(pLo < pMid && pMid < pHi, "larger average tick gives a higher price");
    }

    /// In the pool ETH is token1 (same orientation as mainnet ETH/USDC), so `ds` takes the opposite sign.
    /// Check: feed in the same tick difference; the price must be monotone in −d, not in d.
    function test_eth_is_token1_sign_is_flipped() public {
        _setPoolAvgTick(50);
        (, uint256 pPos) = _uni(); // pool-side avgTick = +50 → engine s = −50
        _setPoolAvgTick(-50);
        (, uint256 pNeg) = _uni(); // pool-side avgTick = −50 → engine s = +50
        assertTrue(pPos < pNeg, "ETH is token1: the larger the pool-side tick, the lower the ETH price (sign flipped)");
        assertEq(pNeg, _priceAtS(50), "matches setting s = +50 directly");
        assertEq(pPos, _priceAtS(-50), unicode"matches setting s = −50 directly");
    }

    /// Return length and return shape are two independent checks, one case each
    function test_uniswap_return_length_and_shape_are_separate_checks() public {
        _freshRound(3000e8);

        pool.setReturnWords(9); // wrong length (normally exactly 8 words)
        (uint8 st,) = _uni();
        assertEq(uint256(st), uint256(uint8(SourceStatus.BAD_RETURN)), unicode"wrong length → BAD_RETURN");

        pool.setReturnWords(8); // right length, all zeros: the four constant words do not match
        (st,) = _uni();
        assertEq(uint256(st), uint256(uint8(SourceStatus.BAD_RETURN)), "wrong shape is also BAD_RETURN");

        pool.setReturnWords(0);
        _restoreDefault();
        (st,) = _uni();
        assertEq(uint256(st), uint256(uint8(SourceStatus.OK)), "positive control: fine once restored");
    }

    // ===== The reported price is always below the value before the error margin =====

    /// The relative error margin `e` is subtracted (biased low), so at a given tick the quote is strictly below the
    /// value without the margin. An implementation-independent way to show it really is subtracted: when `r ≤ e`
    /// the whole source is OUT_OF_RANGE, i.e. when the price is so small the margin eats all of it, the source
    /// gives no price at all.
    function test_price_is_biased_low_and_bails_when_swamped() public {
        // Very small s (price near 0): eaten by the margin → no price, rather than a reported 0 or negative value
        _setS(-880_000);
        (uint8 st, uint256 p) = _uni();
        assertEq(uint256(st), uint256(uint8(SourceStatus.OUT_OF_RANGE)), "no price when the margin eats it all");
        assertEq(p, 0, "p");
        assertEq(o.ethUsdValue(1e18), 0, "so nothing is reserved either");

        // Normal range: prices, and strictly positive
        _restoreDefault();
        (st, p) = _uni();
        assertEq(uint256(st), uint256(uint8(SourceStatus.OK)), "ok");
        assertTrue(p > 0, "price is positive in the normal range");
    }

    // ===== Call rules =====

    /// Too little gas reverts with `OracleGasShort`: an explicit error, rather than quietly treating "could not
    /// read" as "source unavailable" and returning 0 (which would make the caller think the price source is broken).
    function test_read_discipline_gas_short() public {
        bytes memory cd = abi.encodeWithSignature("ethUsdValue(uint256)", uint256(1e18));
        (bool ok, bytes memory ret) = address(o).staticcall{gas: 80_000}(cd);
        assertFalse(ok, "reverts when gas is short");
        assertTrue(ret.length >= 4, "an error with a selector, not an empty OOG revert");
        assertEq(
            bytes4(ret[0]) | (bytes4(ret[1]) >> 8) | (bytes4(ret[2]) >> 16) | (bytes4(ret[3]) >> 24),
            bytes4(keccak256("OracleGasShort()")),
            "reports OracleGasShort"
        );

        // Positive control: with enough gas it returns normally
        (ok,) = address(o).staticcall{gas: 2_000_000}(cd);
        assertTrue(ok, "positive control: succeeds with enough gas");
    }

    /// A source that burns all its gas: `staticcall` forwards a fixed amount, so burning it fails only this source;
    /// the outer call is unaffected (still returns 0 instead of the whole call reverting)
    function test_read_discipline_source_burning_gas_is_contained() public {
        _freshRound(3000e8);
        feed.setGasBurn(400_000); // far above the G_CL = 150,000 it is given
        (uint8 sc,) = _cl();
        assertEq(uint256(sc), uint256(uint8(SourceStatus.CALL_FAILED)), "this source counts as failed");
        assertEq(o.ethUsdValue(1e18), 0, "outer call still returns 0, no revert");
        feed.setGasBurn(0);
        assertTrue(o.ethUsdValue(1e18) > 0, "positive control: fine once it stops burning gas");
    }

    /// `sourceStatus()` never reverts, whatever the state of the sources
    function test_sourceStatus_never_reverts() public {
        feed.setReverting(true);
        pool.setReverting(true);
        (bool ok,) = address(o).staticcall(abi.encodeWithSignature("sourceStatus()"));
        assertTrue(ok, "view does not revert");
        feed.setShortReturnWords(1);
        pool.setReturnWords(1);
        (ok,) = address(o).staticcall(abi.encodeWithSignature("sourceStatus()"));
        assertTrue(ok, "view does not revert");
    }

    /// Chainlink-side `OUT_OF_RANGE` (`answer × FEED_UP` would overflow).
    ///
    /// It is the last check in the chain: non-positive, incomplete round, future timestamp and stale are all
    /// checked first, and only then "would the multiplication overflow". On overflow the source gives no price
    /// (returns 0): no revert, and no wrong number.
    function test_chainlink_out_of_range_when_scaling_would_overflow() public {
        // Threshold: `answer > type(uint256).max / FEED_UP`. 8-decimal feed → `FEED_UP = 1e10`.
        uint256 limit = type(uint256).max / 1e10;

        // Exactly at the threshold: still valid (the check is strictly greater-than)
        _freshRound(int256(limit));
        (uint8 sc0, uint256 p0) = _cl();
        assertEq(uint256(sc0), uint256(uint8(SourceStatus.OK)), "exactly at the bound is still valid");
        assertEq(p0, limit * 1e10, "and the multiplication really works");

        // One more: overflow, no price from this source
        _freshRound(int256(limit + 1));
        _assertDead(SourceStatus.OUT_OF_RANGE, true);

        // Positive control: a normal value prices again
        _freshRound(3000e8);
        (uint8 sc1, uint256 p1) = _cl();
        assertEq(uint256(sc1), uint256(uint8(SourceStatus.OK)), "OK once restored");
        assertEq(p1, 3000e18, "3000e18");
    }

    /// `int56` high-bit check (`tc0 != int256(int56(tc0))`).
    ///
    /// Per its interface the pool should only return `int56`, but `_read` reads raw words in assembly with no ABI
    /// decoding, so a misbehaving (or maliciously replaced) pool can slip in a word with high bits set.
    /// Without the check, `tc1 − tc0` yields an astronomical `d`, and `s` and the price are wrong with it.
    function test_int56_high_bits_are_rejected() public {
        // (1) Clean zero: valid shape, prices normally (so this setup works, and the failures below have no
        // other cause)
        pool.setRawTick0(0);
        (uint8 s0,) = _uni();
        assertEq(uint256(s0), uint256(uint8(SourceStatus.OK)), "clean word: prices normally");

        // (2) Valid negative: `int56(-1)` sign-extends to 32 bytes of ones; the high bits are all 1 but that is
        // correct, and it must not be rejected
        pool.setRawTick0(uint256(int256(int56(-1))));
        (uint8 s1,) = _uni();
        assertEq(uint256(s1), uint256(uint8(SourceStatus.OK)), "sign-extended negative must not be rejected");

        // (3) High bits set: `1 << 100` is outside int56 → BAD_RETURN
        pool.setRawTick0(uint256(1) << 100);
        _assertDead(SourceStatus.BAD_RETURN, false);

        // (4) Endpoint. The `int56` maximum passes the high-bit check, but its average tick is 2e13, far beyond
        // ±887,272, so the next check rejects it as `OUT_OF_RANGE`; one more and the high bits are dirty →
        // `BAD_RETURN`. The two codes differ, so the endpoint is distinguishable; asserting only "no price" here
        // would not show whether the high-bit check exists.
        pool.setRawTick0(uint256(int256(type(int56).max)));
        _assertDead(SourceStatus.OUT_OF_RANGE, false);
        pool.setRawTick0(uint256(int256(type(int56).max)) + 1);
        _assertDead(SourceStatus.BAD_RETURN, false);

        // Positive control
        pool.clearRawTick0();
        _restoreDefault();
        assertTrue(o.ethUsdValue(1e18) > 0, "prices again once the override is cleared");
    }

    // ===== Absolute price anchor =====

    /// The anchor is computed off-chain at high precision, independent of the implementation (tick = +196,257;
    /// ETH is token1, so the sign flips):
    ///   true value = `1.0001^(−196257) × 10^18 × DEC_UP(1e12)` = 2,999,804,309,975,331,015,275
    ///   (≈ 2,999.8043 USD/ETH)
    ///
    /// The assertions state properties, not the number the implementation happens to output: all three rounding
    /// directions go low, so the contract can only give ≤ the true value; and how far low is hard-bounded:
    /// `r = expWad(s)` is about 3e9, so one unit is 3.3e-10 relative; then the error term
    /// `e = ⌈r·1e6/1e18⌉ + 1 = 2` is subtracted, and the result is multiplied by `DEC_UP = 1e12`: a few `DEC_UP`
    /// at most.
    ///
    /// These bounds catch: `DEC_UP` multiplied by 2 (three orders of magnitude), the tick sign inverted (giving
    /// 3.33e20), the wrong `LN_LO`/`LN_HI`, and the error term added instead of subtracted.
    function test_absolute_price_anchor() public view {
        uint256 TRUE_UNI = 2_999_804_309_975_331_015_275;

        (uint8 su, uint256 pu) = _uni();
        assertEq(uint256(su), uint256(uint8(SourceStatus.OK)), "precondition: Uniswap source OK");
        assertLe(pu, TRUE_UNI, "all three rounding directions go low, so never above the true value");
        assertGe(pu, TRUE_UNI - 5e12, "low by only a few DEC_UP, not by an order of magnitude");

        // The Chainlink side is a pure conversion with no approximation, so the exact value can be pinned:
        // 3,000e8 × FEED_UP(1e10)
        (uint8 sc, uint256 pc) = _cl();
        assertEq(uint256(sc), uint256(uint8(SourceStatus.OK)), "precondition: Chainlink source OK");
        assertEq(pc, 3000e18, "scaling an 8-decimal feed to 18 decimals is a pure conversion, pinned to the wei");

        // Lower of the two: in this fixture Uniswap's 2,999.80 is below Chainlink's 3,000
        assertTrue(pu < pc, "precondition: Uniswap is the lower side in this fixture");
        assertEq(o.ethUsdValue(1e18), pu, "USD value of 1 ETH == the lower source");
        assertEq(o.ethUsdValue(3e18), pu * 3, "linear: 3 ETH is exactly 3x (1e18 divides evenly, no rounding)");
    }

    // ===== Constructor checks =====

    uint256 internal ctorChecks;
    PoDeployer internal dep = new PoDeployer();

    /// Deploys an oracle that must be rejected, and compares the full revert data (including arguments).
    ///
    /// Not `vm.expectRevert`: the cheatcode only applies to the next CALL, and contract creation is a CREATE, so it
    /// cannot catch it. The revert bubbles up to the test's own frame, foundry sees "the test reverted while an
    /// expectation is armed" and marks it passed, so nothing after `vm.expectRevert` runs and the test checks
    /// nothing. See the `PoDeployer` comment: `try new ...` does not work either; it takes a real external call.
    function _ctorReverts(
        address feed_,
        address pool_,
        address ethTok_,
        uint32 win_,
        uint256 stale_,
        bytes memory want,
        string memory why
    ) internal {
        try dep.deploy(feed_, pool_, ethTok_, win_, stale_) returns (PriceOracle) {
            revert(string.concat("should have been rejected: ", why));
        } catch (bytes memory err) {
            assertEq(keccak256(err), keccak256(want), why);
            ++ctorChecks;
        }
    }

    function test_constructor_guards() public {
        address F = address(feed);
        address P = address(pool);
        address W = address(weth);
        bytes memory zero = abi.encodeWithSignature("ZeroAddress()");

        _ctorReverts(address(0), P, W, WINDOW, STALE, zero, "feed address is zero");
        _ctorReverts(F, address(0), W, WINDOW, STALE, zero, "pool address is zero");
        _ctorReverts(F, P, address(0), WINDOW, STALE, zero, "pool ETH token address is zero");
        _ctorReverts(F, P, W, 0, STALE, abi.encodeWithSignature("WindowZero()"), "TWAP window is zero");
        _ctorReverts(F, P, W, WINDOW, 0, abi.encodeWithSignature("StalenessZero()"), "staleness limit is zero");

        // Neither side of the pool is that token
        _ctorReverts(
            F,
            P,
            address(stable),
            WINDOW,
            STALE,
            abi.encodeWithSignature("PoolLacksEthToken()"),
            "pool does not hold this token"
        );

        // Unsupported feed decimals: one check at each end, 0 and 19
        feed.setDecimals(0);
        _ctorReverts(
            F,
            P,
            W,
            WINDOW,
            STALE,
            abi.encodeWithSignature("DecimalsUnsupported(uint8)", uint8(0)),
            "feed with 0 decimals"
        );
        feed.setDecimals(19);
        _ctorReverts(
            F,
            P,
            W,
            WINDOW,
            STALE,
            abi.encodeWithSignature("DecimalsUnsupported(uint8)", uint8(19)),
            "feed with 19 decimals"
        );
        feed.setDecimals(8);

        // The pool's ETH token must have exactly 18 decimals (`ed != 18`, not "≤ 18")
        ERC20Mock eth6 = new ERC20Mock("ETH6", "ETH6", 6);
        UniswapV3PoolMock p6 = new UniswapV3PoolMock(address(usdc), address(eth6), AVG_TICK);
        _ctorReverts(
            F,
            address(p6),
            address(eth6),
            WINDOW,
            STALE,
            abi.encodeWithSignature("DecimalsUnsupported(uint8)", uint8(6)),
            "pool ETH token with 6 decimals"
        );

        // Other side above 18 decimals (`od > 18`)
        ERC20Mock big = new ERC20Mock("BIG", "BIG", 19);
        UniswapV3PoolMock pb = new UniswapV3PoolMock(address(big), address(weth), AVG_TICK);
        _ctorReverts(
            F,
            address(pb),
            W,
            WINDOW,
            STALE,
            abi.encodeWithSignature("DecimalsUnsupported(uint8)", uint8(19)),
            "other side of the pool with 19 decimals"
        );

        // Positive control: this test must really run to the end; the counter is the sentinel.
        assertEq(ctorChecks, 10, "all ten constructor checks actually ran");

        // The constructor-parameter getters return the original values
        assertEq(o.FEED(), address(feed), "FEED");
        assertEq(o.POOL(), address(pool), "POOL");
        assertEq(o.POOL_ETH_TOKEN(), address(weth), "POOL_ETH_TOKEN");
        assertEq(uint256(o.TWAP_WINDOW()), uint256(WINDOW), "TWAP_WINDOW");
        assertEq(o.MAX_STALENESS(), STALE, "MAX_STALENESS");
    }

    // ----- Helpers -----

    /// Sets the cumulatives directly in terms of the engine's `ds`.
    /// Convention: `observe([W, 0])` returns `tc0` (W seconds ago) and `tc1` (now), `d = tc1 − tc0`; in this
    /// fixture's pool ETH is token1, so `ds = −d`. Setting `tc1 = 0` and `tc0 = ds` gives the wanted `ds`.
    /// `setAvgTick` cannot be used: the mock's `setTickCumulative` is sticky, and `setAvgTick` does not override it.
    function _setDs(int256 ds) internal {
        pool.setTickCumulative(0, 0);
        pool.setTickCumulative(WINDOW, int56(ds));
    }

    /// Divides exactly to a given `s` (the engine's average tick)

    // ===== Price sources =====

    /// Off-chain exact values of 1.0001^t × 1e18 × DEC_UP(1e12), computed digit by digit to 160 decimal digits,
    /// independent of the implementation. The negative-s anchor in `test_absolute_price_anchor`
    /// (2,999,804,309,975,331,015,275) was recomputed the same way and matches every digit, so each confirms the
    /// other.
    uint256 constant TRUE_POS_196257 = 333_355_078_087_818_178_822_816_171_304_974_498_155;
    uint256 constant TRUE_MAX_TICK =
        340_256_786_836_388_094_050_805_785_052_946_541_066_751_507_546_701_582_068_884_050_462_948;

    /// "The price always errs low" also needs an absolute anchor on the positive-s side.
    /// `ethUsdValue(a) ≤ ⌊a · min(P_cl, P_uni) / 1e18⌋`, with `P_uni` the exact geometric mean price computed at
    /// high precision; `x = s ≥ 0 ? s · LN_LO : s · LN_HI` (lower bound on the exponent).
    ///
    /// The absolute anchor in `test_absolute_price_anchor` has a single point, s = −196257, on the `LN_HI` branch.
    /// With only relative comparisons on the `LN_LO` branch (s ≥ 0), changing the last digit of `LN_LO` scales
    /// everything uniformly, changes no ordering, and goes undetected.
    function test_absolute_price_anchor_positive_side() public {
        _setS(196_257);
        (uint8 st, uint256 p) = _uni();
        assertEq(uint256(st), uint256(uint8(SourceStatus.OK)), "precondition: this test must really get a price");

        // Precondition: positive and negative s give different numbers; otherwise this still tests the
        // negative-s branch
        _setS(-196_257);
        (, uint256 pNeg) = _uni();
        assertTrue(p != pNeg, "precondition: positive and negative s give different prices");

        // The implementation's value must not exceed the off-chain true value; the lower bound allows a relative
        // shortfall of 2e-12
        assertLe(p, TRUE_POS_196257, "price always errs low: never above the exact geometric mean price");
        assertGe(p, TRUE_POS_196257 - TRUE_POS_196257 / 500_000_000_000, "nor too far below it");
    }

    /// `MAX_TICK` boundary. `|s| > MAX_TICK → OUT_OF_RANGE`, `MAX_TICK = 887,272`; the check is strictly
    /// greater-than, so 887,272 is valid and 887,273 is out of range.
    ///
    /// The `_setS(900_000)` case is 12,728 away from the threshold: an implementation that writes `s > MAX_TICK`
    /// as `s > MAX_TICK + 1` (or even `+ 10000`) would still pass it.
    function test_max_tick_boundary() public {
        _setS(887_272);
        (uint8 stIn, uint256 pIn) = _uni();
        assertEq(uint256(stIn), uint256(uint8(SourceStatus.OK)), "inside the boundary: 887,272 is valid");
        assertTrue(pIn > 0, "precondition: inside the boundary it really prices, not merely 'not OUT_OF_RANGE'");
        assertLe(pIn, TRUE_MAX_TICK, "never above the exact value, even at the boundary");

        _setS(887_273);
        (uint8 stOut, uint256 pOut) = _uni();
        assertEq(uint256(stOut), uint256(uint8(SourceStatus.OUT_OF_RANGE)), "one tick more is out of range");
        assertEq(pOut, 0, "no price when out of range");
        assertTrue(stIn != stOut, "precondition: the two sides of the boundary are distinguishable");
        assertEq(o.ethUsdValue(1e18), 0, "ethUsdValue is also 0 when out of range");
    }

    /// Eight-word baseline: `[0x40, 0xa0, 2, tc0, tc1, 2, 0, 0]`.
    /// The expected values of the four shape words, 0x40 / 0xa0 / 2 / 2, are not copied from src.
    function _baseWords() internal pure returns (uint256[8] memory w) {
        w[0] = 0x40;
        w[1] = 0xa0;
        w[2] = 2;
        w[3] = uint256(int256(int56(-196_257 * int256(uint256(WINDOW)))));
        w[4] = 0;
        w[5] = 2;
    }

    /// Change the four shape words one at a time.
    /// "word 0 != 0x40 || word 1 != 0xa0 || word 2 != 2 || word 5 != 2 → BAD_RETURN" is four separate checks.
    /// The all-zero shape from `setReturnWords(8)` only shows "at least one of the four words is wrong →
    /// BAD_RETURN"; it would still pass with any one of the sub-checks deleted.
    function test_return_shape_words_one_at_a_time() public {
        // (1) Baseline: all eight words correct → must be OK, and equal to the wei to the normal ABI path's reading
        // for the same tc pair
        _setS(-196_257);
        (uint8 stAbi, uint256 pAbi) = _uni();
        assertEq(uint256(stAbi), uint256(uint8(SourceStatus.OK)), "precondition: the normal path prices");

        pool.setRawWords(_baseWords());
        (uint8 st0, uint256 p0) = _uni();
        assertEq(uint256(st0), uint256(uint8(SourceStatus.OK)), "precondition: raw-word path prices with correct words");
        assertEq(
            p0,
            pAbi,
            "precondition: raw-word and normal paths agree, else the four negative cases may just mean 'never prices'"
        );

        // (2)–(5) Each case changes exactly one word
        uint256[8] memory w;
        w = _baseWords();
        w[0] = 0x60;
        _assertBadShape(w, "word 0 != 0x40");
        w = _baseWords();
        w[1] = 0xc0;
        _assertBadShape(w, "word 1 != 0xa0");
        w = _baseWords();
        w[2] = 3;
        _assertBadShape(w, "word 2 != 2");
        w = _baseWords();
        w[5] = 3;
        _assertBadShape(w, "word 5 != 2");

        pool.clearRawWords();
    }

    function _assertBadShape(uint256[8] memory w, string memory why) internal {
        pool.setRawWords(w);
        (uint8 st, uint256 p) = _uni();
        assertEq(uint256(st), uint256(uint8(SourceStatus.BAD_RETURN)), why);
        assertEq(p, 0, why);
        assertEq(o.ethUsdValue(1e18), 0, why);
    }

    /// int56 high-bit check on the `tc1` half.
    /// "`tc0` or `tc1` does not fit in int56 → BAD_RETURN" covers two words, so it is two separate checks.
    /// `test_int56_high_bits_are_rejected` only dirties word 3 (tc0) with word 4 written as 0, so it would still
    /// pass with the right-hand check deleted.
    function test_int56_high_bits_on_tc1() public {
        uint256[8] memory w;

        // (1) Dirty high bits → BAD_RETURN
        w = _baseWords();
        w[4] = uint256(1) << 100;
        assertEq(w[3], uint256(int256(int56(-196_257 * int256(uint256(WINDOW))))), "precondition: word 3 is clean");
        _assertBadShape(w, "tc1 high bits dirty (1 << 100)");

        // (2) Just past the int56 upper bound → BAD_RETURN
        w = _baseWords();
        w[4] = uint256(int256(type(int56).max)) + 1;
        _assertBadShape(w, "tc1 = int56.max + 1");

        // (3) Endpoint: int56.max passes the high-bit check and is stopped by the next (tick) check → OUT_OF_RANGE
        // (distinct from (2))
        w = _baseWords();
        w[4] = uint256(int256(type(int56).max));
        pool.setRawWords(w);
        (uint8 st3, uint256 p3) = _uni();
        assertEq(
            uint256(st3), uint256(uint8(SourceStatus.OUT_OF_RANGE)), "int56.max passes high bits, stopped by tick check"
        );
        assertEq(p3, 0, "no price");

        // (4) Positive control: a sign-extended −1 must not be rejected
        w = _baseWords();
        w[4] = uint256(int256(int56(-1)));
        pool.setRawWords(w);
        (uint8 st4, uint256 p4) = _uni();
        assertEq(uint256(st4), uint256(uint8(SourceStatus.OK)), "precondition: sign-extended tc1 must not be rejected");
        assertTrue(p4 > 0, "precondition: this case prices, so the four cases do not pass just because nothing prices");

        pool.clearRawWords();
    }

    /// Mirror pool: the `ETH_IS_TOKEN0 == true` branch.
    ///
    /// `ds = ETH_IS_TOKEN0 ? d : −d` (normalized to the tick-cumulative difference in the "other token / ETH"
    /// direction); in the pool, 1.0001^tick is "token1 raw units / token0 raw units". When ETH is token0,
    /// s = average tick; when it is token1, s = −average tick. Both directions floor ds, so the price always errs
    /// low.
    ///
    /// In the other three `new UniswapV3PoolMock` calls ETH is always token1 (same orientation as the mainnet
    /// ETH/USDC pool), and the last two revert in the constructor anyway, so none reaches the ternary's true branch.
    /// This test must catch an implementation that changes it to `ds = -d` (breaking only the true branch).
    ///
    /// How the comparison works: both pools are set to the same engine ds. The main pool has
    /// `ETH_IS_TOKEN0 == false`, `ds = −d`, and `_setDs(x)` makes `d = −x`, so engine ds = x. The mirror pool has
    /// `ETH_IS_TOKEN0 == true`, `ds = d`, so getting the same x needs `d = x`, i.e. `tickCumulativeAt[WINDOW] = −x`.
    /// Same engine ds ⇒ same s ⇒ equal to the wei on both sides (both pools also have the same `DEC_UP`, 1e12).
    function test_mirror_pool_eth_is_token0() public {
        UniswapV3PoolMock mirror = new UniswapV3PoolMock(address(weth), address(usdc), AVG_TICK);
        PriceOracle om = new PriceOracle(address(feed), address(mirror), address(weth), WINDOW, STALE);

        // Precondition: this test really reaches the true branch
        assertEq(mirror.token0(), address(weth), "precondition: ETH is token0 in the mirror pool");
        assertEq(pool.token1(), address(weth), "precondition: ETH is token1 in the main pool, the opposite direction");

        int256 w = int256(uint256(WINDOW));
        int256[6] memory dsTable = [
            -196_257 * w,
            196_257 * w,
            -(196_257 * w) - 1, // inexact, negative: the round-toward-negative-infinity branch
            w + 1, // inexact, positive
            int256(-1),
            int256(1)
        ];
        uint256 distinct;
        uint256 prev;
        for (uint256 i = 0; i < 6; ++i) {
            int256 ds = dsTable[i];
            assertTrue(ds != 0, "precondition: ds is non-zero, so the two signs are distinguishable");

            _setDs(ds); // main pool: engine ds = ds
            mirror.setTickCumulative(0, 0);
            mirror.setTickCumulative(WINDOW, int56(-ds)); // mirror pool: engine ds is also ds

            (uint8 sa, uint256 pa) = _uni();
            (uint8 sb,, uint256 pb,) = om.sourceStatus();
            assertEq(uint256(sb), uint256(sa), "same status code in both directions");
            assertEq(pb, pa, "same price to the wei in both directions");
            if (i > 0 && pa != prev) ++distinct;
            prev = pa;
        }
        assertTrue(
            distinct >= 3, "precondition: the table yields several distinct prices, not one number compared six times"
        );

        // Absolute anchor: the mirror pool also stays at or below the off-chain exact value (regardless of direction)
        _setDs(196_257 * w);
        mirror.setTickCumulative(0, 0);
        mirror.setTickCumulative(WINDOW, int56(-196_257 * w));
        (uint8 stM,, uint256 pM,) = om.sourceStatus();
        assertEq(uint256(stM), uint256(uint8(SourceStatus.OK)), "mirror pool prices");
        assertLe(pM, TRUE_POS_196257, "mirror direction is also never above the exact geometric mean price");
        assertGe(pM, TRUE_POS_196257 - TRUE_POS_196257 / 500_000_000_000, "nor too far below it");
    }

    function _setS(int256 sTick) internal {
        _setDs(sTick * int256(uint256(WINDOW)));
    }

    function _priceAtS(int256 sTick) internal returns (uint256) {
        _setS(sTick);
        (uint8 st, uint256 q) = _uni();
        assertEq(uint256(st), uint256(uint8(SourceStatus.OK)), "this setup must price");
        return q;
    }

    /// Sets avgTick in the pool's own convention (linearly generated), to check "ETH is token1 → sign flipped"
    function _setPoolAvgTick(int256 tk) internal {
        int256 t1 = int256(uint256(block.timestamp));
        int256 t0 = t1 - int256(uint256(WINDOW));
        pool.setTickCumulative(WINDOW, int56(tk * t0));
        pool.setTickCumulative(0, int56(tk * t1));
    }

    /// Back to the fixture default (`AVG_TICK`)
    function _restoreDefault() internal {
        _setPoolAvgTick(AVG_TICK);
    }

    /// One source is down: `ethUsdValue` must be 0, and that source's status code == `want`
    function _assertDead(SourceStatus want, bool isChainlink) internal view {
        assertEq(o.ethUsdValue(1e18), 0, unicode"either source unavailable → nothing reserved (returns 0)");
        (uint8 su, uint8 sc,,) = o.sourceStatus();
        assertEq(
            uint256(isChainlink ? sc : su),
            uint256(uint8(want)),
            "reason code must be specific, not a blanket BAD_RETURN"
        );
    }
}
