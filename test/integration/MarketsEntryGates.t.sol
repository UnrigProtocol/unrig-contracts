// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {PayIn, PayOut} from "../../src/interfaces/UnrigTypes.sol";
import {ZeroAmount, MarketEnded, InvalidOption, MarketNotActive} from "../../src/interfaces/UnrigErrors.sol";

/// # Entry and exit gates: no zero-amount buy-in, no exit after expiry
///
/// Defect caught:
///   · a `_buyInGuard` that tests `if (amount == 1)` instead of `if (amount == 0)`
///
/// ## Pass/fail criterion
/// A test fails when a call that should be blocked goes through. Note that `ZeroAmount()` in
/// `src/interfaces/UnrigErrors.sol` takes no parameters, so there is no custom error with context to assert on.
/// So this file does not use a bare revert as the pin: every pin is a value / state assertion.
/// The blocked call is swallowed with `try … catch`, then the test asserts that state and balances did not
/// move by a single wei. A defective implementation lets the call execute, so the test fails on
/// `assertEq(amount/count, expected)`, not on a revert.
/// The custom error has its own test (`test_*_named_error`), as supporting evidence only; it does not count
/// toward catching the defect.
///
/// ## Rule
///   · `amount == 0` is rejected.
///     Harm: if a zero-amount buy-in goes through, anyone can mark an option nobody has bought into as `used`
///     (`usedCount += 1`) at zero cost. `finalizedReady = (finalizedCount == usedCount)` is the only gate on
///     the creator fee and the referral fee, so the promoter's and the creator's funds are held until someone
///     runs one more `finalizeOption` on that empty option.
///     It also lets anyone create an empty position key for any `(user, i, pid)`, bloating the key table on
///     the claim side.
///
/// ## Non-degeneracy
/// · The blocked exit must pass every other gate and fail only this one: the position is non-zero and
///   `h ≤ pp`, otherwise the defective implementation is still stopped by a later gate. The precondition
///   tests check this.
/// · The zero-amount tests must target an option nobody has bought into, so `used` has a false→true step
///   to observe.
/// Precondition tests do not catch the defect themselves.
///
/// ## One assertion per test
contract MarketsEntryGatesTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant BUY_BOB = 100e18;
    uint256 constant BUY_CAROL = 300e18;
    uint256 constant H = 40e18; // partial exit: the position stays non-zero, unlike a full exit

    uint40 START;
    uint40 END;
    uint256 midE;
    uint256 midZ; // market with no buy-ins at all; the zero-amount buy-in targets it
    uint256 midF; // buy-ins on 0 and 1; the zero-amount buy-in hits untouched option 2, see finalizedReady

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        fund(BOB);
        fund(CAROL);

        START = uint40(T0);
        END = uint40(T0 + 30 days);

        midE = createMarket(CREATOR, 0, START, END, 3);
        vm.prank(BOB);
        markets.buyIn(midE, 0, BUY_BOB, address(0), PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(midE, 1, BUY_CAROL, address(0), PayIn.STABLE);

        midZ = createMarket(CREATOR, 0, START, END, 3); // deliberately no buy-ins

        midF = createMarket(CREATOR, 0, START, END, 3);
        vm.prank(BOB);
        markets.buyIn(midF, 0, BUY_BOB, address(0), PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(midF, 1, BUY_CAROL, address(0), PayIn.STABLE);

        vm.warp(T0 + 5 days); // market still open for buy-ins (END = T0 + 30 days)
    }

    /// BOB tries a partial exit with the revert swallowed; returns how much he received.
    /// Swallowing is deliberate: these tests pin "state and balances unchanged", not how the call fails.
    function _tryExitCash(uint256 mid) internal returns (uint256 got) {
        uint256 b0 = stable.balanceOf(BOB);
        vm.prank(BOB);
        try markets.exit(mid, 0, 0, H, 0, PayOut(false, false)) {} catch {}
        got = stable.balanceOf(BOB) - b0;
    }

    /// Zero-amount buy-in, revert swallowed
    function _tryZeroBuyIn(uint256 mid, uint8 i) internal {
        vm.prank(BOB);
        try markets.buyIn(mid, i, 0, address(0), PayIn.STABLE) {} catch {}
    }

    // ══════════════════════════════════════════════════════════════════════
    // Zero-amount buy-in
    // ══════════════════════════════════════════════════════════════════════

    // ───── Preconditions: do not catch the defect ─────

    /// The target is an option nobody has bought into, so `used` has a false→true step to observe.
    function test_premise_the_target_option_has_never_been_used() public view {
        assertFalse(markets.optionView(midZ, 0).used, "precondition: nobody has bought into option 0");
        assertEq(uint256(markets.marketView(midZ).usedCount), 0, "precondition: this market has no buy-ins");
        assertFalse(markets.optionView(midF, 2).used, "precondition: option 2 of midF is untouched too");
    }

    /// This buy-in fails only on the zero-amount gate: with the amount changed to 1 wei, the same call succeeds.
    /// Without this test, "the zero-amount buy-in did not go in" could just mean the market is not open or the
    /// option is out of range.
    ///
    /// Side note: a guard written as `if (amount == 1)` also turns this test red, because it wrongly rejects a
    /// legitimate 1 wei buy-in with `ZeroAmount`. That is the opposite harm of the same defect, but it shows up
    /// as a revert, so by the criterion in the file header it does not count as catching it; the pins for that
    /// defect are the count assertions in tests (1), (2), (4) and (5) below.
    function test_premise_the_same_buy_in_succeeds_with_a_nonzero_amount() public {
        vm.prank(BOB);
        markets.buyIn(midZ, 1, 1, address(0), PayIn.STABLE);
        assertEq(
            markets.positionView(midZ, BOB, 1, 0).P, 1, "precondition: the same call with a nonzero amount succeeds"
        );
    }

    // ───── Catching the defect: a missed block fails on a value / state assertion ─────

    /// (1) A zero-amount buy-in must not mark the option as `used` (the `usedCount` counter).
    /// `amount == 0` is rejected.
    /// With `if (amount == 1)`, a zero amount runs through `_buyInWrite`: `o.used = true; m.usedCount += 1;`.
    function test_zero_amount_buy_in_does_not_bump_usedCount() public {
        _tryZeroBuyIn(midZ, 0);
        assertEq(
            uint256(markets.marketView(midZ).usedCount),
            0,
            "a zero-amount buy-in must not count the option in usedCount"
        );
    }

    /// (2) The same on the option view: `used` must still be false.
    function test_zero_amount_buy_in_leaves_the_option_unused() public {
        _tryZeroBuyIn(midZ, 0);
        assertFalse(markets.optionView(midZ, 0).used, "a zero-amount buy-in must not mark the option used");
    }

    /// (3) Control (not a pin; also passes on the defective implementation): no principal appears in the books.
    /// Even if a zero-amount buy-in goes through, `amount == 0` does not change `totalPrincipal`: it is 0 either
    /// way. It is kept to record two harms separately, "principal out of thin air" and "a used option out of
    /// thin air": the harm of this defect is not in the money, only in the counts in (1), (2), (4) and (5).
    function test_control_no_principal_appears_out_of_thin_air() public {
        _tryZeroBuyIn(midZ, 0);
        assertEq(markets.marketView(midZ).totalPrincipal, 0, "control: even an admitted zero amount adds no principal");
    }

    /// (4) The real harm: one zero-amount buy-in holds up `finalizedReady`.
    /// `finalizedReady = (finalizedCount == usedCount)` is the only gate on the creator fee and the referral fee.
    /// Once someone marks option 2 as `used` at zero cost, `usedCount = 3` while only two options have buy-ins,
    /// so after 0 and 1 are finalized `finalizedReady` is still false: the creator's and the promoter's funds
    /// are held until someone runs one more `finalizeOption` on the empty option.
    function test_a_zero_buy_in_must_not_block_finalizedReady() public {
        _tryZeroBuyIn(midF, 2); // attack: mark option 2, never bought into, as used at zero cost
        vm.warp(uint256(END) + 1 hours);
        markets.finalizeOption(midF, 0);
        markets.finalizeOption(midF, 1);
        assertTrue(
            markets.marketView(midF).finalizedReady,
            "once both options with buy-ins are finalized, the denominator must be final"
        );
    }

    /// (5) The same as a number: exactly two options, 0 and 1, are used.
    function test_usedCount_stays_at_the_two_real_options() public {
        _tryZeroBuyIn(midF, 2);
        assertEq(uint256(markets.marketView(midF).usedCount), 2, "only two options have buy-ins");
    }

    /// (6) Supporting evidence (does not count toward catching the defect): the custom error is `ZeroAmount`.
    /// `ZeroAmount()` takes no parameters, so only the error itself can be asserted.
    function test_named_error_is_ZeroAmount() public {
        vm.prank(BOB);
        vm.expectRevert(ZeroAmount.selector);
        markets.buyIn(midZ, 0, 0, address(0), PayIn.STABLE);
    }

    /// One buy-in with the revert swallowed; returns how much BOB actually paid.
    /// Swallowing is deliberate: the pin is "money and state unchanged", not how the call fails.
    function _tryBuyInPaid(uint256 mid, uint8 i, uint256 amount) internal returns (uint256 paid) {
        uint256 b0 = stable.balanceOf(BOB);
        vm.prank(BOB);
        try markets.buyIn(mid, i, amount, address(0), PayIn.STABLE) {} catch {}
        paid = b0 - stable.balanceOf(BOB);
    }

    // ══════════════════════════════════════════════════════════════════════
    // Exit after expiry (`Markets._exitGuard`)
    // ══════════════════════════════════════════════════════════════════════
    //
    // Line under test: `if (block.timestamp >= en) revert MarketEnded(mid, en);`
    //
    // Rule: WP Ch.1, "1.2 Early Exit and Penalty Pricing" lets any position exit early at any time before the
    // market expires. "Before expiry" is the boundary of that right, not a qualifier.
    // The line also protects the rule in WP Ch.1, "1.1 Risk Duration Integral (T_acc)" that each option's final
    // T_acc is locked when the market expires: `_exitAdvance` uses an unclamped `block.timestamp`, and its source
    // comment `// < endTime, no clamp needed` says it relies on the line under test. Without that line, an exit
    // writes `m.tG` / `o.tI` straight to a time after expiry.
    //
    // Harm: (1) after expiry and before the result is final, the result is often already clear, so an informed
    // holder can exit risk-free after the fact, take the net at the pre-expiry price and leave the loss to the
    // counterparties who stay; (2) worse, once anyone has exited after expiry, both syncs in `finalizeOption`
    // become no-ops and `dTotal` locks in a polluted T, so the allocation weight of every winner on that option
    // is wrong (tests (7) and (8) below).
    //
    // Criterion as in the file header: the pins are value / state assertions; the custom error has its own
    // test, as supporting evidence only.

    /// Warps to `t`, then BOB tries a partial exit (revert swallowed); returns how much he received.
    /// Swallowing is deliberate: these tests pin "money and state unchanged", not how the call fails.
    function _tryExitCashAt(uint256 mid, uint256 t) internal returns (uint256 got) {
        vm.warp(t);
        return _tryExitCash(mid);
    }

    // ───── Preconditions: do not catch the defect ─────

    /// This exit fails only on the market-expired gate: one second before END the same call succeeds and money
    /// actually arrives.
    /// Without this test, "no exit after expiry" could just mean another gate (no position / h > pp) stopped it
    /// first, and the tests below would pass either way.
    function test_premise_the_same_exit_succeeds_one_second_before_end() public {
        assertTrue(
            _tryExitCashAt(midE, uint256(END) - 1) > 0,
            "precondition: the same exit succeeds one second before END, so only the expiry gate is in the way"
        );
    }

    /// The target still holds a live position and `h ≤ pp` holds (partial exit, non-zero afterwards);
    /// otherwise the defective implementation is still stopped by `NoPosition` / `ExceedsPosition` in
    /// `_exitGuard`.
    function test_premise_bob_still_holds_a_position_at_end() public {
        vm.warp(uint256(END));
        assertEq(markets.positionView(midE, BOB, 0, 0).P, BUY_BOB, "precondition: BOB's position is intact at END");
        assertTrue(H < BUY_BOB, "precondition: partial exit, so a blocked exit and a full exit differ");
    }

    // ───── Catching the defect: a missed block fails on a value / state assertion ─────

    /// (1) From END on, the exiter gets nothing (WP Ch.1, "1.2 Early Exit and Penalty Pricing").
    /// The boundary sits on END itself, not END+1: it is the first instant the whitepaper forbids.
    /// This also catches a defect that weakens `>=` to `>`.
    function test_exit_at_end_pays_the_exiter_nothing() public {
        assertEq(
            _tryExitCashAt(midE, uint256(END)), 0, "exit is allowed only before expiry: from END on, the exiter gets 0"
        );
    }

    /// (2) Exiting 30 days after END also pays nothing (WP Ch.1, "1.2 Early Exit and Penalty Pricing").
    /// Kept separate from (1): the hole is not just a crack at the instant of expiry; it stays open forever.
    function test_exit_long_after_end_pays_the_exiter_nothing() public {
        assertEq(
            _tryExitCashAt(midE, uint256(END) + 30 days), 0, "an exit after expiry must be blocked: the exiter gets 0"
        );
    }

    /// (3) A blocked exit must not touch the position's principal (WP Ch.1, "1.2 Early Exit and Penalty Pricing").
    /// Kept separate from (1): measuring only what was received misses the half where state changed but no
    /// money went out yet.
    function test_exit_at_end_leaves_the_position_intact() public {
        _tryExitCashAt(midE, uint256(END));
        assertEq(
            markets.positionView(midE, BOB, 0, 0).P,
            BUY_BOB,
            "a blocked exit after expiry must not touch the position principal"
        );
    }

    /// (4) A blocked exit must not touch M (`totalPrincipal`) (WP Ch.1, "1.2 Early Exit and Penalty Pricing").
    /// M is the market-wide pricing denominator (`B = M − W` and `M/(M − h)` in `ExitMath.exitStep`); if it is
    /// still reduced after expiry, the whole penalty curve of those who stay is computed on the wrong line.
    function test_exit_at_end_does_not_move_total_principal() public {
        _tryExitCashAt(midE, uint256(END));
        assertEq(
            markets.marketView(midE).totalPrincipal, BUY_BOB + BUY_CAROL, "a blocked exit after expiry must not touch M"
        );
    }

    /// (5) The penalty pool must not grow (WP Ch.1, "1.2 Early Exit and Penalty Pricing").
    /// The penalty pool goes into the profit pool (WP Ch.2); booking into it after expiry changes the numerator
    /// after the split has been fixed.
    function test_exit_at_end_does_not_grow_the_penalty_pool() public {
        _tryExitCashAt(midE, uint256(END));
        assertEq(
            markets.marketView(midE).penaltyPool,
            0,
            "a blocked exit after expiry must not book anything into the penalty pool"
        );
    }

    /// (6) Pool side: not a single wei of the settlement asset may leave Markets
    /// (WP Ch.1, "1.2 Early Exit and Penalty Pricing").
    function test_exit_at_end_moves_no_money_out_of_the_pool() public {
        vm.warp(uint256(END));
        uint256 b0 = stable.balanceOf(address(markets));
        _tryExitCash(midE);
        assertEq(stable.balanceOf(address(markets)), b0, "no funds may leave the pool after expiry");
    }

    /// (7) Final-value lock of WP Ch.1, "1.1 Risk Duration Integral (T_acc)": `W` must not change after expiry.
    /// This test is a pure count with no arithmetic assumption: in the defective implementation the post-expiry
    /// exit reduces `o.W` from 100e18 to 60e18 (in `_exitWrite`), and `finalizeOption` locks the denominator
    /// with that shrunken W via `wAll = o.W * tv − o.D`.
    function test_post_end_exit_must_not_shrink_the_option_weight() public {
        _tryExitCashAt(midE, uint256(END) + 30 days);
        markets.finalizeOption(midE, 0);
        assertEq(markets.optionView(midE, 0).W, BUY_BOB, "final values lock at expiry: W must not change afterwards");
    }

    /// (8) The same on T_acc: a post-expiry exit pushes T past the final value it should be locked at
    /// (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
    ///
    /// The expected value is neither a hard-coded constant nor taken from a prior run: `optionView` clamps to
    /// `min(now, endTime)` internally (`_gNow` → `MarketAcc.clamp`), so the value read at `END` is the T at
    /// expiry itself; it serves as the reference.
    ///
    /// Causal chain in the defective implementation: `_exitAdvance` feeds the unclamped `block.timestamp` into
    /// `_syncGlobal` / `_syncOption`, so `m.tG` and `o.tI` are written as END+30d and `o.T` is pushed past its
    /// final value. Then `_syncGlobal(m, en)` / `_syncOption(o, m.G, en)` in `finalizeOption` both become no-ops
    /// because `en ≤ tG` / `en ≤ tI` (the `t > tG` check in `_syncGlobal` and `t > tI` in `_syncOption` are
    /// false), so `wAll` locks the T from 30 days after expiry into `dTotal`.
    /// The view side is the same: `t = clamp(endTime) = END < o.tI`, so `tAt` returns the polluted `o.T` as is.
    function test_post_end_exit_must_not_pollute_the_locked_T() public {
        vm.warp(uint256(END));
        uint256 tEnd = markets.optionView(midE, 0).T; // T at END = final value (the view clamps by itself)
        _tryExitCashAt(midE, uint256(END) + 30 days); // defective: succeeds, pushes tG / tI past END
        markets.finalizeOption(midE, 0);
        assertEq(
            markets.optionView(midE, 0).T, tEnd, "the final T_acc is locked at expiry; nothing can move it afterwards"
        );
    }

    /// (9) Supporting evidence (does not count toward catching the defect): the custom error is
    /// `MarketEnded(mid, endTime)`.
    /// Unlike the other two gates in this file, `MarketEnded` takes parameters, so `mid` and `endTime` are
    /// asserted too; a revert from any other cause does not make it pass.
    function test_named_error_is_MarketEnded() public {
        vm.warp(uint256(END));
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(MarketEnded.selector, midE, END));
        markets.exit(midE, 0, 0, H, 0, PayOut(false, false));
    }

    // ══════════════════════════════════════════════════════════════════════
    // Buy-in with an out-of-range option index (`Markets._buyInGuard`)
    //
    // Line under test: `if (i >= m.n) revert InvalidOption();`
    //
    // This is the only option-index bounds check on the whole buy-in path: `opt[mid][i]` is a mapping, so
    // `i = n` reads a valid empty slot instead of reverting out of bounds, and `_buyInWrite` does not check
    // `i < m.n` itself when it writes `o.used = true; m.usedCount += 1;`; it relies entirely on this guard.
    //
    // The harm is one-way and irreversible: `finalizeOption` has its own `if (i >= m.n) revert InvalidOption();`,
    // so an out-of-range option can never be finalized, while `finalizedReady = (finalizedCount == usedCount)`
    // (in `settleInputs`, `claimInputs` and the views).
    // ⟹ Without this guard, anyone can put 1 wei on `i = n` and push `usedCount` to a value `finalizedCount`
    // can never reach; that market's `finalizedReady` stays false from then on.
    //
    // The impact stops there, no exaggeration: only two places in `Settlement` read `finalizedReady`, both in
    // `_entitled`: the creator-fee branch and the referral branch. On the creator-fee branch the `!c.hasPromo`
    // bypass (`e.cFee = r.cF; ... return e;`) comes before the `finalizedReady` check. So
    //   · referral fee: always held (nothing bypasses its check);
    //   · creator fee: held only when the market has a promoter (with no promoter it takes the bypass and is
    //     paid as usual).
    // Trader claims, bonds and refunds do not look at this flag and are unaffected.
    // (`settleInputs.finalizedReady` in `Markets` is not consumed by `Settlement._compute`.)
    //
    // Criterion as in the file header: the pins are value / state assertions with the revert swallowed by
    // try/catch; the custom error has its own test, as supporting evidence only. The out-of-range buy-in reuses
    // the existing `_tryBuyInPaid`.
    // ══════════════════════════════════════════════════════════════════════

    address constant PROMO = address(0x9201);

    /// Out-of-range option index = `n` itself (valid indices are 0 … n−1). Read from the view, not hard-coded as 3.
    function _oob(uint256 mid) internal view returns (uint8) {
        return markets.marketView(mid).n;
    }

    /// Creates a market with a promoter: 3 options like the other markets in this file, a real buy-in with a
    /// referral ID on option 0, one without on option 1, and option 2 never touched.
    /// No separate setUp: promoter registration and market creation happen here, reusing CREATOR / BOB / CAROL /
    /// BUY_* / END. The start must be the current time (`MarketFactory.createMarket` rejects
    /// `startTime < block.timestamp` with `StartInPast`).
    function _promoMarket() internal returns (uint256 mid) {
        vm.prank(PROMO);
        admin.registerPromoter();
        mid = createMarket(CREATOR, 0, uint40(block.timestamp), END, 3);
        vm.prank(BOB);
        markets.buyIn(mid, 0, BUY_BOB, PROMO, PayIn.STABLE); // with a referral ID ⟹ hasPromo
        vm.prank(CAROL);
        markets.buyIn(mid, 1, BUY_CAROL, address(0), PayIn.STABLE);
    }

    /// Moves the market to LOCKED: expiry → the creator reports locally within the 12-hour Creator Exclusive
    /// Reporting Period → the verification window passes with no challenge.
    /// Pure time travel; touches neither money nor option counts.
    function _lockTo(uint256 mid, uint8 option) internal {
        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        outcome.report(mid, option, PayIn.STABLE);
        vm.warp(uint256(END) + 1 hours + 12 hours + 1);
    }

    /// One claim with the revert swallowed; returns the settlement asset this account received (every market in
    /// this file has assetIdx = 0).
    ///
    /// The calldata is assembled by hand on purpose: `ClaimItem` / `ItemKind` live in `UnrigTypes.sol`, and the
    /// import at the top of this file takes only `PayIn` / `PayOut`; a type import just for this section is not
    /// worth it.
    /// Layout per `Settlement.claim(ClaimItem[] calldata, PayOut calldata)`:
    /// `ClaimItem { uint8 kind; uint256 mid; uint256 a; uint256 b; }` is four static words, and
    /// `PayOut { bool convertStable; bool convertEth; }` is two static words placed directly in the head,
    /// so head = [items offset 0x60][false][false], and at 0x60 = [length 1][kind][mid][a][b].
    /// The selector is `settlement.claim.selector`, not a hand-copied signature.
    /// kind takes `ItemKind`: 2 = CREATOR_FEE, 3 = REFERRAL; per the `ClaimItem` convention, CREATOR_FEE has
    /// a = b = 0 and REFERRAL has a = option, b = 0.
    function _tryClaim(address who, uint8 kind, uint256 mid, uint256 a) internal returns (uint256 got) {
        bytes memory cd = abi.encodeWithSelector(
            settlement.claim.selector, uint256(0x60), false, false, uint256(1), uint256(kind), mid, a, uint256(0)
        );
        uint256 b0 = stable.balanceOf(who);
        vm.prank(who);
        (bool ok,) = address(settlement).call(cd);
        if (!ok) return 0; // revert ⟹ nothing received; the pin is the money, not the error name
        got = stable.balanceOf(who) - b0;
    }

    // ───── Preconditions: do not catch the defect ─────

    /// The target `i = n` is an empty slot, so `used` has a false→true step to observe.
    /// `opt[mid][n]` is a valid mapping key and reading it does not revert; that is exactly why this guard is
    /// needed.
    function test_premise_the_out_of_range_slot_starts_empty() public view {
        assertFalse(
            markets.optionView(midZ, _oob(midZ)).used, "precondition: out-of-range slot opt[mid][n] starts empty"
        );
        assertEq(uint256(markets.marketView(midZ).usedCount), 0, "precondition: this market has no buy-ins");
    }

    /// This buy-in fails only on the out-of-range gate: same 1 wei, same call, with `i` changed from `n` to the
    /// last valid index `n − 1`, succeeds at once.
    /// Without this test, "the out-of-range buy-in did not go in" could just mean the time window / zero amount
    /// / CAP gate stopped it first, and the six tests below would pass either way.
    function test_premise_the_same_1wei_buy_in_succeeds_at_the_last_legal_option() public {
        uint8 last = _oob(midZ) - 1;
        assertEq(
            _tryBuyInPaid(midZ, last, 1),
            1,
            unicode"precondition: with valid index n−1 the same 1 wei buy-in succeeds"
        );
        assertEq(
            markets.positionView(midZ, BOB, last, 0).P,
            1,
            "precondition: the position really exists; no other gate stopped it"
        );
    }

    /// Without the out-of-range buy-in, the chain itself works: once the two options with buy-ins are
    /// finalized, `finalizedReady` is true.
    /// Without this test, the three tests below ("same result after the out-of-range buy-in") could not tell
    /// whether the chain was broken already or broken by the line under test.
    function test_premise_a_clean_market_reaches_finalizedReady() public {
        vm.warp(uint256(END) + 1 hours);
        markets.finalizeOption(midF, 0);
        markets.finalizeOption(midF, 1);
        assertTrue(
            markets.marketView(midF).finalizedReady,
            "precondition: undisturbed, finalizing the two options with buy-ins makes the denominator final"
        );
    }

    /// The promoter is registered and this market really has a promoter.
    /// These are the exact preconditions for the "creator fee is held" half (`Settlement._entitled`): with
    /// `pid == 0` the referral branch returns empty, and with `!hasPromo` the creator fee takes the bypass;
    /// if either fails, the two tests below would pass either way.
    function test_premise_the_promoter_is_registered_and_the_market_has_one() public {
        uint256 mid = _promoMarket();
        assertTrue(
            admin.promoterId(PROMO) != 0,
            "precondition: promoter registered; otherwise the referral branch returns empty"
        );
        assertTrue(
            markets.claimInputs(mid, CREATOR, 3, 0, 0).hasPromo,
            "precondition: the market has a promoter, so the creator fee is gated by finalizedReady"
        );
    }

    /// Without the out-of-range buy-in, the creator fee of a market with a promoter can be claimed
    /// (precondition for the test below).
    function test_premise_a_healthy_promo_market_pays_the_creator_fee() public {
        uint256 mid = _promoMarket();
        _lockTo(mid, 0);
        markets.finalizeOption(mid, 0);
        markets.finalizeOption(mid, 1);
        assertTrue(_tryClaim(CREATOR, 2, mid, 0) > 0, "precondition: undisturbed, the creator fee is paid out");
    }

    /// Without the out-of-range buy-in, the referral fee can be claimed too (precondition for the test below).
    function test_premise_a_healthy_promo_market_pays_the_referral_fee() public {
        uint256 mid = _promoMarket();
        _lockTo(mid, 0);
        markets.finalizeOption(mid, 0);
        markets.finalizeOption(mid, 1);
        assertTrue(_tryClaim(PROMO, 3, mid, 0) > 0, "precondition: undisturbed, the referral fee is paid out");
    }

    // ───── Catching the defect (core): a missed block fails on a value / state assertion ─────

    /// (1) An out-of-range buy-in must not take a single wei from the trader.
    /// Without the guard, `_buyInGuard` lets the call through to `PayoutLib.collect` and the 1 wei is actually
    /// pulled; the attack costs exactly that 1 wei, which is what makes it dangerous.
    function test_out_of_range_buy_in_takes_no_money_from_the_trader() public {
        assertEq(
            _tryBuyInPaid(midZ, _oob(midZ), 1),
            0,
            "an out-of-range buy-in must be blocked: the trader pays not a single wei"
        );
    }

    /// (2) An out-of-range buy-in must not advance `usedCount`; this is the root of the whole harm chain.
    /// `_buyInWrite` does not check `i < m.n` itself, so without the guard `usedCount` goes to 1, and the same
    /// check in `finalizeOption` means `finalizedCount` can never catch up.
    function test_out_of_range_buy_in_does_not_bump_usedCount() public {
        _tryBuyInPaid(midZ, _oob(midZ), 1);
        assertEq(uint256(markets.marketView(midZ).usedCount), 0, "an out-of-range option must not count in usedCount");
    }

    /// (3) The same on the option view: `used` of the out-of-range slot must still be false.
    /// Kept separate from (2): `used` is a one-way false→true step that can never be undone once set (which is
    /// what "can never be finalized" below refers to).
    function test_out_of_range_option_stays_unused() public {
        uint8 n = _oob(midZ);
        _tryBuyInPaid(midZ, n, 1);
        assertFalse(markets.optionView(midZ, n).used, "an out-of-range option must not be marked used");
    }

    /// (4) No position key may appear on an out-of-range option.
    /// `pos[mid][user][n][pid]` is also a valid mapping key, and `_buyInWrite` would write it all the same.
    function test_out_of_range_buy_in_creates_no_position() public {
        uint8 n = _oob(midZ);
        _tryBuyInPaid(midZ, n, 1);
        assertEq(markets.positionView(midZ, BOB, n, 0).P, 0, "no position on an out-of-range option");
    }

    /// (5) Pool side: not a single wei of the settlement asset may flow into Markets.
    /// Kept separate from (1): measuring only the payer misses the half where the money went elsewhere.
    function test_out_of_range_buy_in_moves_no_money_into_the_pool() public {
        uint256 b0 = stable.balanceOf(address(markets));
        _tryBuyInPaid(midZ, _oob(midZ), 1);
        assertEq(
            stable.balanceOf(address(markets)), b0, "a blocked out-of-range buy-in must move no funds into the protocol"
        );
    }

    /// (6) The pricing state (M) must not advance.
    /// `_buyInWrite` adds amount to `totalPrincipal`. M is the market-wide pricing denominator; padding it with
    /// 1 wei from an option that does not exist puts ghost principal into everyone's curve.
    function test_out_of_range_buy_in_does_not_move_total_principal() public {
        _tryBuyInPaid(midZ, _oob(midZ), 1);
        assertEq(markets.marketView(midZ).totalPrincipal, 0, "a blocked out-of-range buy-in must not touch M");
    }

    // ───── Catching the defect (consequences): pinning the chain itself ─────

    /// (7) One out-of-range buy-in must not hold up `finalizedReady`.
    /// `finalizedReady = (finalizedCount == usedCount)`.
    /// With the guard, that call reverts, state is unchanged, and finalizing the two options with buy-ins makes
    /// the denominator final. Without it, `usedCount = 3` while `finalizeOption(mid, 3)` is stopped by its own
    /// bounds check, so `finalizedCount` tops out at 2 and this market's `finalizedReady` stays false forever.
    function test_out_of_range_buy_in_must_not_block_finalizedReady() public {
        _tryBuyInPaid(midF, _oob(midF), 1); // attack: 1 wei on i = n
        vm.warp(uint256(END) + 1 hours);
        markets.finalizeOption(midF, 0);
        markets.finalizeOption(midF, 1);
        assertTrue(
            markets.marketView(midF).finalizedReady,
            "once both options with buy-ins are finalized, the denominator must be final"
        );
    }

    /// (8) In a market with a promoter, the creator fee must still be claimable (the `finalizedReady` check on
    /// the creator-fee branch of `Settlement._entitled`).
    /// This is the conditional half of the impact: the `!c.hasPromo` bypass comes before that check, so the
    /// creator fee is held by this flag only when the market has a promoter; this test's market is that case.
    function test_out_of_range_buy_in_must_not_block_the_creator_fee() public {
        uint256 mid = _promoMarket();
        _tryBuyInPaid(mid, _oob(mid), 1); // attack: 1 wei on i = n
        _lockTo(mid, 0);
        markets.finalizeOption(mid, 0);
        markets.finalizeOption(mid, 1);
        assertTrue(_tryClaim(CREATOR, 2, mid, 0) > 0, "a 1 wei out-of-range buy-in must not hold up the creator fee");
    }

    /// (9) The referral fee must still be claimable (the `finalizedReady` check on the referral branch of
    /// `Settlement._entitled`).
    /// This is the unconditional half of the impact: nothing bypasses that check, so in every market with a
    /// promoter the referral fee is held by this one 1 wei out-of-range buy-in.
    function test_out_of_range_buy_in_must_not_block_the_referral_fee() public {
        uint256 mid = _promoMarket();
        _tryBuyInPaid(mid, _oob(mid), 1); // attack: 1 wei on i = n
        _lockTo(mid, 0);
        markets.finalizeOption(mid, 0);
        markets.finalizeOption(mid, 1);
        assertTrue(_tryClaim(PROMO, 3, mid, 0) > 0, "a 1 wei out-of-range buy-in must not hold up the referral fee");
    }

    // ───── Supporting evidence and controls (none count toward catching the defect) ─────

    /// (10) Supporting evidence: the custom error is `InvalidOption`.
    /// `InvalidOption()` takes no parameters, so only the error itself can be asserted.
    function test_named_error_is_InvalidOption() public {
        // `_oob()` is itself an external call (`markets.marketView`), and arguments are evaluated before the call.
        // Written as `vm.expectRevert(...); markets.buyIn(mid, _oob(mid), ...)`, expectRevert would apply to
        // `marketView`, which does not revert ⟹ "next call did not revert as expected".
        // The value must be read before expectRevert.
        uint8 n = _oob(midZ);
        vm.prank(BOB);
        vm.expectRevert(InvalidOption.selector);
        markets.buyIn(midZ, n, 1, address(0), PayIn.STABLE);
    }

    /// (11) Control (passes either way): an out-of-range option can never be finalized, so the damage in (7), (8)
    /// and (9) is irreversible.
    /// `finalizeOption` has the same `i >= m.n` check itself, and it comes before `MarketNotEnded` and
    /// `OptionNeverUsed`: even long after expiry, and even with that slot's `used` set, the call still hits
    /// `InvalidOption`.
    /// In other words, once the defective implementation has pushed `usedCount` up, there is no way to recover
    /// (the zero-amount buy-in above can at least be undone by running one more `finalizeOption` on the empty
    /// option; this one cannot).
    function test_control_the_out_of_range_option_can_never_be_finalized() public {
        uint8 n = _oob(midZ); // as above: read the value before expectRevert
        vm.warp(uint256(END) + 1 hours);
        vm.expectRevert(InvalidOption.selector);
        markets.finalizeOption(midZ, n);
    }

    /// (12) Control (passes either way): in a market without a promoter, the creator fee is not gated.
    /// This test marks the boundary; it is not a pin: the `if (!c.hasPromo) { e.cFee = r.cF; ... return e; }`
    /// bypass in `Settlement._entitled` comes before the `finalizedReady` check, so midF (neither buy-in has a
    /// referral ID) pays out without a single `finalizeOption`.
    /// The expected value is the same either way; the impact is exactly this wide and no wider:
    /// the referral fee is always held; the creator fee is held only when the market has a promoter.
    function test_control_without_a_promoter_the_creator_fee_is_not_gated() public {
        _tryBuyInPaid(midF, _oob(midF), 1); // reverts with the guard; without it, pushes usedCount to 3
        _lockTo(midF, 0);
        assertTrue(
            _tryClaim(CREATOR, 2, midF, 0) > 0,
            "no promoter: the hasPromo bypass pays in full without waiting for wrap-up; the flag does not apply"
        );
    }

    // ══════════════════════════════════════════════════════════════════════
    // Buy-in after expiry / before the open period (`Markets._buyInGuard`)
    // (After-expiry end: WP Ch.1, "1.1 Risk Duration Integral (T_acc)". The before-start end is not in the
    // whitepaper; it is an implementation rule.)
    // ══════════════════════════════════════════════════════════════════════
    //
    // Line under test:
    //   `if (!(block.timestamp >= st && block.timestamp < en)) revert MarketNotActive(mid, st, en);`
    // One line covers both ends: left `now >= startTime`, right `now < endTime`.
    // With the whole line removed, a `buyIn` after expiry runs to completion, takes money and writes state.
    //
    // Rule: WP Ch.1, "1.1 Risk Duration Integral (T_acc)" locks each option's final T_acc when the market
    // expires, so expiry is the boundary of the buy-in window. WP Ch.1, "1.2 Early Exit and Penalty Pricing"
    // sets the same boundary on the exit side (exit only before the market expires). Buy-in and exit are the
    // two sides of one rule.
    //
    // Is the buy-in side also unclamped? Yes.
    // `_exitAdvance` has
    //   `uint40 t = uint40(block.timestamp); // < endTime, no clamp needed`
    // and `_buyInWrite` has the identical line with the identical comment:
    //   `uint40 t = uint40(block.timestamp); // < endTime, no clamp needed`
    // Both then call `_syncGlobal(m, t)` → `_syncOption(o, m.G, t)`.
    // So "no clamp needed" in that comment relies on exactly the line under test. Without it, a buy-in after
    // expiry writes `m.tG` / `o.tI` to a time after expiry and pushes `o.T` past its final value; then
    // `_syncGlobal(m, en)` / `_syncOption(o, m.G, en)` in `finalizeOption` both become no-ops because
    // `en ≤ tG` / `en ≤ tI` (the `t > tG` check in `_syncGlobal` and `t > tI` in `_syncOption` are false), and
    // `wAll` locks the polluted T into `dTotal`. It is the same pollution chain as on the exit side, so test (9)
    // follows test (8) of the exit group.
    //
    // Harm: (1) after expiry and before the result is final, the result is often already clear, so buying in
    // then opens a position risk-free after the fact, at the expense of the counterparties who stay;
    // (2) worse, once anyone has bought in after expiry, the locked final T of that option is polluted and the
    // allocation weight of every winner on that option is wrong (test (9)).
    //
    // Criterion as in the file header: the pins are value / state assertions with the revert swallowed by
    // try/catch; the custom error has its own test (`MarketNotActive` takes parameters, all three are
    // asserted), as supporting evidence only. Expected values all come from fixture constants or views, never
    // magic numbers.

    /// Warps to `t`, then BOB tries one buy-in (revert swallowed); returns how much he actually paid.
    /// Swallowing is deliberate: these tests pin "money and state unchanged", not how the call fails.
    function _tryBuyInPaidAt(uint256 mid, uint256 t, uint8 i, uint256 amount) internal returns (uint256 paid) {
        vm.warp(t);
        return _tryBuyInPaid(mid, i, amount);
    }

    /// A market that is not open yet: it starts 10 days from now. Used for the left end of the line.
    /// `MarketFactory.createMarket` only rejects `startTime < block.timestamp` (`StartInPast`), so a future
    /// start is valid and the existing fixture can create it.
    function _futureMarket() internal returns (uint256 mid, uint40 st) {
        st = uint40(block.timestamp + 10 days);
        mid = createMarket(CREATOR, 0, st, uint40(uint256(st) + 30 days), 3);
    }

    // ───── Preconditions: do not catch the defect ─────

    /// This buy-in fails only on the market-expired gate: one second before END the same call succeeds, money
    /// actually leaves and the position is actually created.
    /// Without this test, "no buy-in after expiry" could just mean the market-not-found / option index / zero
    /// amount / CAP gate stopped it first, and the tests below would pass either way.
    function test_premise_the_same_buy_in_succeeds_one_second_before_end() public {
        assertEq(
            _tryBuyInPaidAt(midZ, uint256(END) - 1, 0, BUY_BOB),
            BUY_BOB,
            "precondition: the same buy-in succeeds one second before END, so only the expiry gate is in the way"
        );
        assertEq(
            markets.positionView(midZ, BOB, 0, 0).P,
            BUY_BOB,
            "precondition: the position really exists; no other gate stopped it"
        );
    }

    /// The target is a market nobody has bought into (midZ), so every test below starts from a clean zero
    /// baseline: position 0, principal 0, reservation 0, `used` false, `usedCount` 0; once the defective
    /// implementation lets the call through there is a 0→non-zero step.
    /// "Option 0 of midZ is untouched" is asserted by `test_premise_the_target_option_has_never_been_used`;
    /// this test adds the other two items (still 0 at END).
    function test_premise_midZ_is_a_clean_zero_baseline_at_end() public {
        vm.warp(uint256(END));
        assertEq(markets.marketView(midZ).reserved, 0, "precondition: midZ holds no $UNRIG reservation");
        assertEq(markets.positionView(midZ, BOB, 0, 0).P, 0, "precondition: BOB has no position in midZ");
    }

    // ───── Catching the defect: a missed block fails on a value / state assertion ─────

    /// (1) From END on, not a single wei may leave the trader's account
    /// (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
    /// The boundary sits on END itself, not END+1: the `en` side is `block.timestamp < en`, so buying in is
    /// already disallowed at END. Testing at END also catches a defect that weakens `<` to `<=`.
    /// Without the line, `PayoutLib.collect` → `Converter.pull` actually pulls BUY_BOB from BOB.
    function test_buy_in_at_end_takes_no_money_from_the_trader() public {
        assertEq(
            _tryBuyInPaidAt(midZ, uint256(END), 0, BUY_BOB),
            0,
            "no buy-in from expiry on: the trader pays not a single wei"
        );
    }

    /// (2) Pool side: not a single wei of the settlement asset may flow into Markets
    /// (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
    /// Kept separate from (1): measuring only the payer misses the half where the money went elsewhere;
    /// `Converter.pull` pays Markets directly.
    function test_buy_in_at_end_moves_no_money_into_the_pool() public {
        vm.warp(uint256(END));
        uint256 b0 = stable.balanceOf(address(markets));
        _tryBuyInPaid(midZ, 0, BUY_BOB);
        assertEq(stable.balanceOf(address(markets)), b0, "no funds may flow into the pool after expiry");
    }

    /// (3) No position key may appear (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
    /// Kept separate from (1): measuring only money misses the half where state was written but no money moved.
    function test_buy_in_at_end_creates_no_position() public {
        _tryBuyInPaidAt(midZ, uint256(END), 0, BUY_BOB);
        assertEq(markets.positionView(midZ, BOB, 0, 0).P, 0, "no position after expiry");
    }

    /// (4) The pricing state (M) must not advance (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
    /// `_buyInWrite` adds amount to `totalPrincipal`. M is an input to market-wide pricing
    /// (`B = M − W` and `M/(M − h)` in `ExitMath.exitStep`); if it is still increased after expiry, the whole
    /// penalty curve of those who stay is computed on the wrong line (the same harm as (4) in the exit group).
    function test_buy_in_at_end_does_not_move_total_principal() public {
        _tryBuyInPaidAt(midZ, uint256(END), 0, BUY_BOB);
        assertEq(markets.marketView(midZ).totalPrincipal, 0, "a blocked buy-in after expiry must not touch M");
    }

    /// (5) An option nobody has touched must not be marked `used` (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
    /// `used` is a one-way false→true step (`o.used = true;` in `_buyInWrite`).
    function test_buy_in_at_end_leaves_the_option_unused() public {
        _tryBuyInPaidAt(midZ, uint256(END), 0, BUY_BOB);
        assertFalse(markets.optionView(midZ, 0).used, "no option may be marked used after expiry");
    }

    /// (6) The same as a number: `usedCount` must not advance (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
    /// `finalizedReady = (finalizedCount == usedCount)` is the only gate on the creator fee and the referral fee;
    /// one extra used option after expiry holds other people's money (the same harm chain as (4) in the
    /// zero-amount group).
    function test_buy_in_at_end_does_not_bump_usedCount() public {
        _tryBuyInPaidAt(midZ, uint256(END), 0, BUY_BOB);
        assertEq(uint256(markets.marketView(midZ).usedCount), 0, "no option may count in usedCount after expiry");
    }

    /// (7) $UNRIG reservation side: no global minting quota may be taken after expiry
    /// (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
    /// WP Ch.6, "Total Supply and Issuance": each buy-in reserves 10x its USDC-equivalent amount. In a stablecoin
    /// market `req = 10 × BUY_BOB`; `UnrigMintLedger.reserve` caps at the global available quota and does not
    /// revert, so `m.reserved` advances.
    function test_buy_in_at_end_reserves_no_unrig() public {
        _tryBuyInPaidAt(midZ, uint256(END), 0, BUY_BOB);
        assertEq(markets.marketView(midZ).reserved, 0, "a buy-in after expiry must not take $UNRIG reserved quota");
    }

    /// (8) A buy-in 30 days after END also gets nothing in (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
    /// Kept separate from (1): the hole is not just a crack at the instant of expiry; it stays open forever.
    function test_buy_in_long_after_end_takes_no_money_from_the_trader() public {
        assertEq(
            _tryBuyInPaidAt(midZ, uint256(END) + 30 days, 0, BUY_BOB),
            0,
            "a buy-in after expiry (even 30 days later) must be blocked: the trader pays not a single wei"
        );
    }

    /// (9) Final-value lock of WP Ch.1, "1.1 Risk Duration Integral (T_acc)": a post-expiry buy-in must not
    /// pollute the locked T (written like test (8) of the exit group).
    ///
    /// `_buyInWrite` and `_exitAdvance` have the identical
    /// `uint40 t = uint40(block.timestamp); // < endTime, no clamp needed`; the buy-in side is just as unclamped,
    /// so the pollution chain of the exit side holds unchanged.
    ///
    /// The expected value is neither a hard-coded constant nor taken from a prior run: `optionView` clamps to
    /// `min(now, endTime)` internally (`_gNow` → `MarketAcc.clamp`), so the value read at `END` is the T at
    /// expiry itself; it serves as the reference.
    ///
    /// Causal chain in the defective implementation: the buy-in at END+30d feeds the unclamped
    /// `block.timestamp` into `_syncGlobal` / `_syncOption`, so `m.tG` and `o.tI` are written as END+30d and
    /// `o.T` is pushed past its final value. Then `_syncGlobal(m, en)` / `_syncOption(o, m.G, en)` in
    /// `finalizeOption` both become no-ops because `en ≤ tG` / `en ≤ tI` (the `t > tG` check in `_syncGlobal`
    /// and `t > tI` in `_syncOption` are false), so `wAll` locks the T from 30 days after expiry into `dTotal`.
    /// The view side is the same: `t = clamp(endTime) = END < o.tI`, so `tAt` returns the polluted `o.T` as is.
    ///
    /// The target must be option 0 of midE (`o.W = BUY_BOB ≠ 0`): `tAt` freezes when `w == 0`, so in an empty
    /// market like midZ T cannot move at all and the harm is invisible.
    /// The time must also be after END: exactly at END, `_buyInWrite` syncs to END itself and T is not pushed
    /// past it. This test covers the "hole stays open forever" side; the boundary side is covered by (1), (3),
    /// (4), (5), (6) and (7).
    function test_post_end_buy_in_must_not_pollute_the_locked_T() public {
        vm.warp(uint256(END));
        uint256 tEnd = markets.optionView(midE, 0).T; // T at END = final value (the view clamps by itself)
        _tryBuyInPaidAt(midE, uint256(END) + 30 days, 0, BUY_BOB); // defective: succeeds, pushes tG / tI past END
        markets.finalizeOption(midE, 0);
        assertEq(
            markets.optionView(midE, 0).T, tEnd, "the final T_acc is locked at expiry; nothing can move it afterwards"
        );
    }

    /// (10) Supporting evidence (does not count toward catching the defect): the custom error is
    /// `MarketNotActive(mid, startTime, endTime)`.
    /// As with (9) of the exit group, it takes parameters, so all three are asserted; a revert from any other
    /// cause does not make it pass.
    function test_named_error_is_MarketNotActive() public {
        vm.warp(uint256(END));
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSelector(MarketNotActive.selector, midZ, START, END));
        markets.buyIn(midZ, 0, BUY_BOB, address(0), PayIn.STABLE);
    }

    // ───── Left end of the same line: before the open period (`now < startTime`) ─────
    //
    // The condition `!(now >= st && now < en)` covers both ends. With the whole line removed, the left end is
    // open too: a position can be opened before the market opens. The harm mirrors the right end: getting in
    // ahead of everyone with the initial snapshot `T = 0`; and `t` in `_buyInWrite` is unclamped here too, so
    // `m.tG` / `o.tI` are written to a time before startTime.

    /// Precondition: this buy-in fails only on the not-yet-open gate. It sits on `startTime` itself:
    /// the left end is `block.timestamp >= st`, so at the start instant the same call must succeed.
    /// (This also pins the left boundary: weakening `>=` to `>` turns this test red.)
    function test_premise_the_same_buy_in_succeeds_exactly_at_start_time() public {
        (uint256 midS, uint40 st) = _futureMarket();
        assertEq(
            _tryBuyInPaidAt(midS, uint256(st), 0, BUY_BOB),
            BUY_BOB,
            "precondition: the same buy-in succeeds at startTime, so only the not-open gate is in the way"
        );
    }

    /// (11) Catches the defect: one second before the start, a buy-in must not take a single wei from the trader.
    function test_buy_in_before_start_takes_no_money_from_the_trader() public {
        (uint256 midS, uint40 st) = _futureMarket();
        assertEq(
            _tryBuyInPaidAt(midS, uint256(st) - 1, 0, BUY_BOB),
            0,
            "no buy-in before the market opens: the trader pays not a single wei"
        );
    }

    /// (12) The same as state: no position before the open period.
    function test_buy_in_before_start_creates_no_position() public {
        (uint256 midS, uint40 st) = _futureMarket();
        _tryBuyInPaidAt(midS, uint256(st) - 1, 0, BUY_BOB);
        assertEq(markets.positionView(midS, BOB, 0, 0).P, 0, "no position before the market opens");
    }
}
