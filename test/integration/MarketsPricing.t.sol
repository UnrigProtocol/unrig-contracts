// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {FixedPointMathLib} from "../../src/lib/FixedPointMathLib.sol";
import {PayIn, PayOut} from "../../src/interfaces/UnrigTypes.sol";

/// The two frozen branches of the pricing accumulators, and the three-layer ledger of partial exits.
///
/// Bugs here are silent and hit everyone. Once `W·T − D` is wrong enough to underflow, 0.8 checked arithmetic makes
/// `settleInputs.wWeight` revert, so nobody on the winning option can claim anything, while the end-to-end scenarios
/// stay green (that path never takes these branches).
///
/// Both share one directed sequence: exit to empty → advance time → re-enter → partial exit.
/// The tests target `_syncGlobal`, `_syncOption` and the partial-exit bookkeeping in `exit` (all in `Markets.sol`).
contract MarketsPricingTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant DAVE = address(0xDA7E);
    address constant PROMO = address(0x9201);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant BUY = 1_000e18;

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
        END = uint40(T0 + 365 days); // long, to leave room for advancing time
        mid = createMarket(CREATOR, 0, START, END, 3);
    }

    function _buyIn(address who, uint8 opt, uint256 amt, address promoter) internal {
        vm.prank(who);
        markets.buyIn(mid, opt, amt, promoter, PayIn.STABLE);
    }

    function _exit(address who, uint8 opt, uint32 pid, uint256 h) internal {
        vm.prank(who);
        markets.exit(mid, opt, pid, h, 0, PayOut(false, false));
    }

    // ===== Two frozen branches =====

    /// No weight accrues between market creation and the first buy-in.
    /// (`G == 0` is asserted as `marketView` reports it: the `tG` field is filled in with "now", so asserting it
    /// literally would fail spuriously.)
    function test_no_weight_accrues_before_the_first_buy_in() public {
        assertEq(markets.marketView(mid).G, 0, "G is 0 at creation");
        vm.warp(T0 + 10 days);
        assertEq(markets.marketView(mid).G, 0, "G is still 0 after ten empty days");
        assertEq(markets.marketView(mid).M, 0, "principal is still 0 too");

        _buyIn(BOB, 0, BUY, address(0));
        vm.warp(T0 + 11 days);
        assertTrue(markets.marketView(mid).G > 0, "G starts moving only once there is money");
    }

    /// G freezes when `M == 0` (and nothing divides by zero): once the whole market has exited, G does not move as
    /// time advances; it resumes when someone enters again.
    function test_freezes_when_market_is_empty() public {
        _buyIn(BOB, 0, BUY, address(0));
        vm.warp(T0 + 5 days);
        uint256 gBefore = markets.marketView(mid).G;
        assertTrue(gBefore > 0, "precondition: G is already moving");

        _exit(BOB, 0, 0, BUY); // the whole market exits
        assertEq(markets.marketView(mid).M, 0, "precondition: the market is empty");

        uint256 gAtEmpty = markets.marketView(mid).G;
        vm.warp(T0 + 20 days);
        assertEq(markets.marketView(mid).G, gAtEmpty, "G frozen while empty");
        vm.warp(T0 + 40 days);
        assertEq(markets.marketView(mid).G, gAtEmpty, "still frozen twenty days later");

        _buyIn(CAROL, 1, BUY, address(0)); // someone enters again
        vm.warp(T0 + 41 days);
        assertTrue(markets.marketView(mid).G > gAtEmpty, "G resumes after re-entry");
    }

    /// When `W_i == 0` the option's T freezes, and `GI` must move forward with it.
    ///
    /// Without moving `GI` forward (deleting the `o.GI = …` update in `Markets._syncOption`), the large rise in G
    /// during the empty period stays in `dg = G − GI`, and after the option is re-entered its T stays flat for a long
    /// time: the people on that option would sit out a stretch of risk duration for nothing.
    function test_option_T_freezes_while_empty_and_resumes_after_refill() public {
        _buyIn(BOB, 0, BUY, address(0));
        _buyIn(CAROL, 1, BUY, address(0)); // the other option always has money, so M > 0 and G keeps moving

        vm.warp(T0 + 5 days);
        uint256 tAtExit = markets.optionView(mid, 0).T;

        _exit(BOB, 0, 0, BUY); // option 0 exits to empty, option 1 stays
        assertEq(markets.optionView(mid, 0).W, 0, "precondition: option 0 is empty");
        assertTrue(markets.marketView(mid).M > 0, "precondition: the market still has money, G keeps moving");
        uint256 tFrozen = markets.optionView(mid, 0).T;

        vm.warp(T0 + 30 days);
        assertTrue(markets.marketView(mid).G > 0, "G is indeed rising");
        assertEq(markets.optionView(mid, 0).T, tFrozen, "option 0's T frozen while empty");

        // re-enter, then advance a little
        _buyIn(DAVE, 0, BUY, address(0));
        uint256 tOnRefill = markets.optionView(mid, 0).T;
        assertEq(tOnRefill, tFrozen, "no growth yet at the moment of entry");
        vm.warp(T0 + 31 days);
        assertTrue(
            markets.optionView(mid, 0).T > tOnRefill, "T resumes right after re-entry (GI moved forward with it)"
        );
        assertTrue(tAtExit <= tFrozen, "T never decreases");
    }

    /// The `∫dt/M` accrued while empty goes to nobody: the re-entering buy gets the snapshot taken at the freeze
    function test_refill_snapshot_is_the_frozen_value() public {
        _buyIn(BOB, 0, BUY, address(0));
        _buyIn(CAROL, 1, BUY, address(0));
        vm.warp(T0 + 5 days);
        _exit(BOB, 0, 0, BUY);
        uint256 tFrozen = markets.optionView(mid, 0).T;

        vm.warp(T0 + 30 days);
        _buyIn(DAVE, 0, BUY, address(0));
        // the new position's D = P × snapshot, and the snapshot is T at the moment of the freeze
        assertEq(markets.positionView(mid, DAVE, 0, 0).D, BUY * tFrozen, "snapshot is the frozen value");
        assertEq(markets.positionView(mid, DAVE, 0, 0).profitWeight, 0, "just entered, profit weight is 0");
    }

    // ===== Three-layer ledger of partial exits =====

    /// A partial exit scales D proportionally, and it must use the 512-bit `fullMulDiv`.
    /// This test also shows that the two common shortcuts give different numbers; otherwise the assertion would test
    /// nothing.
    function test_partial_exit_scales_D_with_512bit_muldiv() public {
        _buyIn(BOB, 0, BUY, address(0));
        _buyIn(CAROL, 1, 3 * BUY, address(0));
        vm.warp(T0 + 17 days + 7 hours + 13); // an awkward moment, so nothing divides evenly
        _buyIn(BOB, 0, 7 * BUY + 3, address(0)); // another buy on the same key, so D becomes an irregular number

        uint256 pp = markets.positionView(mid, BOB, 0, 0).P;
        uint256 d = markets.positionView(mid, BOB, 0, 0).D;
        assertTrue(d > 0 && pp > 0, "precondition: the position is not empty");

        uint256 h = pp / 3 + 1; // exit about a third, deliberately not evenly divisible
        uint256 want = FixedPointMathLib.fullMulDiv(d, pp - h, pp);

        // the shortcuts give a different number, which is what lets this test tell them apart
        uint256 naive1 = d - h * (d / pp);
        assertTrue(naive1 != want, unicode"`d − h·(d/pp)` differs from the correct result");

        _exit(BOB, 0, 0, h);
        assertEq(markets.positionView(mid, BOB, 0, 0).D, want, "D scaled by the 512-bit ratio");
        assertEq(markets.positionView(mid, BOB, 0, 0).P, pp - h, "P reduced by the exit amount");
    }

    /// The remaining profit weight must never go negative (under 0.8 checked arithmetic, negative means the whole call
    /// reverts)
    function test_remaining_profit_weight_never_underflows() public {
        _buyIn(BOB, 0, BUY, address(0));
        _buyIn(CAROL, 1, BUY, address(0));
        for (uint256 k = 1; k <= 6; ++k) {
            vm.warp(T0 + k * 3 days + k * 1111);
            uint256 pp = markets.positionView(mid, BOB, 0, 0).P;
            if (pp <= 1) break;
            _exit(BOB, 0, 0, pp / 4 + 1);
            // if this reads, `P·T − D` did not underflow (the view does exactly this subtraction)
            uint256 w = markets.positionView(mid, BOB, 0, 0).profitWeight;
            uint256 wo = markets.optionView(mid, 0).profitWeightTotal;
            assertTrue(w <= wo, "a single position's profit weight does not exceed the option total");
        }
    }

    /// The three layers move together: the sums over position keys, options and the market must match, checked after
    /// every step
    function test_three_layers_stay_consistent_across_a_sequence() public {
        _buyIn(BOB, 0, BUY, PROMO); // with a promoter
        _buyIn(CAROL, 0, 2 * BUY, address(0)); // same option, different key
        _buyIn(DAVE, 1, 3 * BUY, PROMO);
        _check3("after buy-in");

        // Advance time first, then add a promoted buy: at T0, T == 0 and the position's D is 0 too, so an exit then
        // always has `dD` == 0 and a wrong subtraction in the promoter layer would go unnoticed.
        // This buy makes the `dD` of the exit below really nonzero.
        vm.warp(T0 + 6 days + 1234);
        _buyIn(BOB, 0, 2 * BUY, PROMO);
        assertTrue(markets.positionView(mid, BOB, 0, PID).D > 0, "precondition: this promoted position has nonzero D");
        assertTrue(markets.promoterOption(mid, PROMO, 0).Sr > 0, "precondition: the promoter layer is nonzero too");
        _check3("after the added buy");

        vm.warp(T0 + 9 days + 777);
        uint256 sr0 = markets.promoterOption(mid, PROMO, 0).Sr;
        uint256 dp0 = markets.optionView(mid, 0).Dp;
        _exit(BOB, 0, PID, BUY / 3);
        assertTrue(
            markets.promoterOption(mid, PROMO, 0).Sr < sr0,
            "precondition: this exit really reduced the promoter layer's Sr (dD nonzero)"
        );
        assertEq(
            sr0 - markets.promoterOption(mid, PROMO, 0).Sr,
            dp0 - markets.optionView(mid, 0).Dp,
            "the promoter layer and the option layer lose the same dD"
        );
        _check3("after partial exit");

        vm.warp(T0 + 15 days + 55);
        _exit(DAVE, 1, PID, 3 * BUY); // full exit, which also empties this option
        _check3("after exiting to empty");
        assertEq(markets.optionView(mid, 1).W, 0, "option 1 is empty");
        assertEq(markets.optionView(mid, 1).Wp, 0, "promoted principal is zero too");
        assertEq(markets.optionView(mid, 1).D, 0, "D is zero");
        assertEq(markets.optionView(mid, 1).Dp, 0, "Dp is zero");
        assertEq(markets.positionView(mid, DAVE, 1, PID).P, 0, "position P is zero");
        assertEq(markets.positionView(mid, DAVE, 1, PID).D, 0, "position D is zero");
        assertEq(markets.positionView(mid, DAVE, 1, PID).res, 0, "position reservation is zero");

        vm.warp(T0 + 20 days);
        _buyIn(DAVE, 1, BUY, address(0)); // re-enter after the option emptied
        _check3("after re-entry");
    }

    /// What the three layers must satisfy:
    ///   Σ_key P == o.W; Σ_key D == o.D; Σ_pid Wr == o.Wp; Σ_pid Sr == o.Dp;
    ///   Σ_pid Er == efrozP ≤ efroz
    function _check3(string memory tag) internal view {
        // this market has three options; scan all of them, not just two
        for (uint8 i = 0; i < 3; ++i) {
            uint256 sumP;
            uint256 sumD;
            address[3] memory who = [BOB, CAROL, DAVE];
            uint32[2] memory pids = [uint32(0), PID];
            for (uint256 a = 0; a < who.length; ++a) {
                for (uint256 b = 0; b < pids.length; ++b) {
                    sumP += markets.positionView(mid, who[a], i, pids[b]).P;
                    sumD += markets.positionView(mid, who[a], i, pids[b]).D;
                }
            }
            assertEq(sumP, markets.optionView(mid, i).W, string.concat(tag, " sumP == o.W"));
            assertEq(sumD, markets.optionView(mid, i).D, string.concat(tag, " sumD == o.D"));

            // there is only one promoter, so Σ_pid is just its own entry
            assertEq(
                markets.promoterOption(mid, PROMO, i).Wr,
                markets.optionView(mid, i).Wp,
                string.concat(tag, " sumWr == o.Wp")
            );
            assertEq(
                markets.promoterOption(mid, PROMO, i).Sr,
                markets.optionView(mid, i).Dp,
                string.concat(tag, " sumSr == o.Dp")
            );
        }
        uint256 sumEr;
        for (uint8 i = 0; i < 3; ++i) {
            sumEr += markets.promoterOption(mid, PROMO, i).Er;
        }
        assertEq(sumEr, markets.marketView(mid).efrozP, string.concat(tag, " sumEr == efrozP"));
        assertLe(markets.marketView(mid).efrozP, markets.marketView(mid).efroz, string.concat(tag, " efrozP <= efroz"));
    }

    /// A random buy-in / exit sequence: after every step the three layers still match, and nothing ever reverts.
    /// This test also probes the branch where `froz` is clamped to zero.
    function testFuzz_random_sequence_keeps_layers_consistent(uint256 seed) public {
        address[3] memory who = [BOB, CAROL, DAVE];
        for (uint256 k = 0; k < 14; ++k) {
            uint256 x = uint256(keccak256(abi.encode(seed, k)));
            vm.warp(block.timestamp + bound(x, 1, 5 days));
            address a = who[x % 3];
            uint8 opt = uint8((x >> 8) % 3);
            uint32 pid = ((x >> 16) % 2 == 0) ? PID : uint32(0);

            if ((x >> 24) % 3 != 0) {
                // buy in
                vm.prank(a);
                markets.buyIn(mid, opt, bound(x >> 32, 1e15, 5_000e18), pid == 0 ? address(0) : PROMO, PayIn.STABLE);
            } else {
                // exit part of this key
                uint256 pp = markets.positionView(mid, a, opt, pid).P;
                if (pp < 2) continue;
                uint256 h = bound(x >> 40, 1, pp);
                vm.prank(a);
                markets.exit(mid, opt, pid, h, 0, PayOut(false, false));
            }
            _check3(string.concat("step", _u(k)));
            _assertM();
        }
    }

    /// Market-level principal conservation: `totalPrincipal == Σ_option W`
    function test_market_principal_equals_sum_of_options() public {
        _buyIn(BOB, 0, BUY, PROMO);
        _buyIn(CAROL, 1, 2 * BUY, address(0));
        _buyIn(DAVE, 2, 3 * BUY, PROMO);
        _assertM();
        vm.warp(T0 + 8 days + 321);
        _exit(DAVE, 2, PID, BUY);
        _assertM();
        _exit(CAROL, 1, 0, 2 * BUY);
        _assertM();
    }

    function _assertM() internal view {
        uint256 s;
        for (uint8 i = 0; i < 3; ++i) {
            s += markets.optionView(mid, i).W;
        }
        assertEq(markets.marketView(mid).totalPrincipal, s, unicode"totalPrincipal == Σ option principal");
        assertEq(markets.marketView(mid).M, s, "M in the view is the same number");
    }
}
