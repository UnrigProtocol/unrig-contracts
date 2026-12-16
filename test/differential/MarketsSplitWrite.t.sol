// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {SplitMirror} from "../base/SplitMirror.sol";
import {IMarkets} from "../../src/interfaces/IMarkets.sol";
import {Converter} from "../../src/Converter.sol";
import {PayIn, PayOut, SettleOrder, Debit, SettleInputs} from "../../src/interfaces/UnrigTypes.sol";

/// Runs the write paths on the via-IR artifact and diffs its storage slot by slot against the legacy artifact.
///
/// Covers `buyIn` / `exit` / `finalizeOption` / `applySettlement` / `payClaims` executing on the bytecode compiled
/// with via-IR.
///
/// Each check has a negative control ("change one side only, the diff must show it"); without it, `firstDiff == max`
/// could just mean the wrong slots were compared or neither side wrote anything.
///
/// `finalizeOption` carries real arithmetic: `_syncGlobal` / `_syncOption` advance both accumulators, then
/// `wAll = o.W * tv − o.D` and `wPromo = o.Wp * tv − o.Dp` are locked into `dTotal` / `pprom`. This is the computation
/// that locks the final T_acc at market expiry (WP Ch.1, "1.1 Risk Duration Integral (T_acc)") and produces the
/// promoter weight ratio's denominator `dTotal` and numerator `pprom` (WP Ch.7).
///
/// ===== Every authorization is real; nothing is mocked =====
///
/// - Minting right: `unrig.registerMinter(split)` goes through the owner's real entry point and takes effect after
///   `_REG_DELAY`. The split's `held` on the token ledger is then topped up with a real `reserve` call to match the
///   mirrored `m.reserved` (the mirror copies the two reservations made before the split existed); the token ledger
///   is not edited with `vm.store`.
/// - Converter: the split gets its own `conv2`, built from the same source, whose `_MARKETS` points at the split.
///   Each is a constructor argument of the other (`_MARKETS` is immutable); nonce prediction breaks the cycle, and the
///   test asserts the prediction was right.
/// - `exit` / `payClaims` with `PayOut(false, false)` send directly from the contract and never enter the Converter.
/// - The caller checks of `applySettlement` / `payClaims` come from constructor arguments (`SETTLEMENT` / `CLAIMS`);
///   the test pranks as the real Settlement address, not a stand-in.

contract MarketsSplitWriteTest is TestBase, Live, SplitMirror {
    address private constant CREATOR = address(0xC0);
    address private constant BOB = address(0xB0B);
    address private constant CAROL = address(0xCA401);
    uint256 private constant T0 = 1_700_000_000;
    uint256 private constant BUY_BOB = 100e18;
    uint256 private constant BUY_CAROL = 300e18;
    uint256 private constant BUY_DAVE = 250e18;

    uint40 private START;
    uint40 private END;
    uint256 private mid;
    address private split;
    /// Converter dedicated to the split: same source as `conv`, but its `_MARKETS` points at the split.
    /// This is what lets the test avoid mocks; see the file header.
    Converter private conv2;
    address private constant DAVE = address(0xDA4E);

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
        mid = createMarket(CREATOR, 0, START, END, 3);

        // Both options hold real positions; otherwise the finalize arithmetic degenerates to all zeros
        // and the diff tests nothing
        vm.prank(BOB);
        markets.buyIn(mid, 0, BUY_BOB, address(0), PayIn.STABLE);
        vm.warp(T0 + 3 days); // spread the entry snapshots so both accumulators actually advance
        vm.prank(CAROL);
        markets.buyIn(mid, 1, BUY_CAROL, address(0), PayIn.STABLE);

        split = _deploySplit();
        _mirror();

        // Make the split a real minter instead of mocking `reserve`:
        // `registerMinter` is an owner entry point and takes effect after `_REG_DELAY` (168 hours).
        // Jumping 7 days still lands inside [START, END) (END = T0 + 30 days), so the market does not expire.
        vm.prank(OWNER);
        unrig.registerMinter(split);
        vm.warp(block.timestamp + 7 days);

        // Top up the split's `held` on the token ledger to match the mirrored `m.reserved`.
        // The mirror copied the market-level `reserved` (including the BOB / CAROL reservations, made before the split
        // existed), but the split has only called `reserve` for calls it made itself. If the two disagree,
        // `applySettlement` hits `ReserveMismatch(0, r, held)`.
        // The top-up goes through the real `reserve` entry point, not `vm.store` on the token ledger: the latter
        // would make these numbers ones the test wrote rather than ones the token contract computed.
        uint256 mirrored = markets.settleInputs(mid, 0).reserved;
        assertTrue(mirrored != 0, "precondition: mirrored reserved is nonzero, otherwise this step is pointless");
        vm.prank(split);
        unrig.reserve(mirrored);

        // The buyer needs allowances on both sides: `conv` takes payment for the unsplit side, `conv2` for the split.
        fund(DAVE);
        vm.prank(DAVE);
        stable.approve(address(conv2), type(uint256).max);
    }

    function _deploySplit() private returns (address a) {
        // Deployment order: conv2 (n) → split (n+1). conv2's `_MARKETS` is immutable and can only be set at
        // construction, and its value is the split's address: each is a constructor argument of the other, solved
        // by nonce prediction. The `MarketsSplit` constructor runs `new MarketMath()`, which uses the split's own
        // nonce 1, not this account's. A wrong prediction would make conv2 trust the wrong address; the
        // `assertEq(a, at)` at the end of this function catches that.
        address at = computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        conv2 = new Converter(address(usdc), address(stable), address(weth), address(psm), at, address(staking));
        bytes memory cc = vm.getCode("out-ir-chk/MarketsSplit.sol/MarketsSplit.json");
        // 12 constructor arguments, encoded in three groups (legacy stack limit: a dozen-plus locals at once
        // hit Stack too deep)
        a = createFrom(
            bytes.concat(
                cc,
                abi.encode(
                    address(admin), address(factory), address(settlement), address(settlement), address(outcome)
                ),
                abi.encode(address(unrig), address(oracle), address(staking), address(conv2)),
                abi.encode(address(stable), address(weth), true)
            )
        );
        assertTrue(a != address(0), "MarketsSplit deployment failed");
        assertEq(a, at, "nonce prediction must hit, otherwise conv2 trusts a different address");
    }

    function _mktBase() private view returns (uint256) {
        return mk(mid, S_MKT);
    }

    function _optBase(uint8 i) private view returns (uint256) {
        return mk(uint256(i), mk(mid, S_OPT));
    }

    /// Base slot of a position key: `pos[mid][user][i][pid]`.
    function _posBase(address user, uint8 i, uint32 pid) private view returns (uint256) {
        return mk(uint256(pid), mk(uint256(i), mkA(user, mk(mid, S_POS))));
    }

    /// Copies every relevant slot of this market to the split: the market record plus three options.
    /// Position slots are not copied: `finalizeOption` does not read `pos` (it only touches market- and option-level
    /// values). The `buyIn` tests use a fresh position key (DAVE, option 2) that is empty on both sides.
    function _mirror() private {
        cpSlot(address(markets), split, S_MARKET_COUNT);
        cpRun(address(markets), split, _mktBase(), N_MKT);
        for (uint8 i; i < 3; ++i) {
            cpRun(address(markets), split, _optBase(i), N_OPT);
        }
    }

    // ===== Preconditions (these do not catch the defect themselves) =====

    /// The two sides run different bytecode. Without this test, every diff below degenerates into a contract
    /// compared with itself.
    function test_premise_two_distinct_artifacts() public view {
        assertTrue(split.code.length != 0, "precondition: MarketsSplit has runtime code");
        assertTrue(
            keccak256(split.code) != keccak256(address(markets).code),
            "precondition: the two sides are different artifacts (legacy vs via-IR), otherwise the diff is meaningless"
        );
    }

    /// The mirror really copied the state: before finalizing, both sides are slot-for-slot identical.
    /// Without this test, "identical after finalizing" could just mean neither side changed.
    function test_premise_mirror_puts_both_sides_in_the_same_state() public view {
        assertEq(
            firstDiff(address(markets), split, _mktBase(), N_MKT),
            type(uint256).max,
            "precondition: market record slot-for-slot identical after mirroring"
        );
        for (uint8 i; i < 3; ++i) {
            assertEq(
                firstDiff(address(markets), split, _optBase(i), N_OPT),
                type(uint256).max,
                "precondition: options slot-for-slot identical after mirroring"
            );
        }
    }

    /// Finalizing really changes state; otherwise the next test would compare two unchanged sides.
    /// Measured on the legacy side: `finalizedCount` goes from 0 to 1 and `dTotal` from 0 to nonzero.
    /// The check does not depend on view field names: it compares the 12 + 5 slots before and after finalizing.
    /// View fields would tie this test to the fields of `MarketInfo`, and that struct can change.
    /// The slot numbers are guaranteed by `storageLayout`.
    function test_premise_finalize_actually_changes_state() public {
        vm.warp(uint256(END) + 1);
        bytes32[] memory m0 = new bytes32[](N_MKT);
        for (uint256 i; i < N_MKT; ++i) {
            m0[i] = vm.load(address(markets), bytes32(_mktBase() + i));
        }
        bytes32[] memory o0 = new bytes32[](N_OPT);
        for (uint256 i; i < N_OPT; ++i) {
            o0[i] = vm.load(address(markets), bytes32(_optBase(0) + i));
        }

        markets.finalizeOption(mid, 0);

        uint256 moved;
        for (uint256 i; i < N_MKT; ++i) {
            if (vm.load(address(markets), bytes32(_mktBase() + i)) != m0[i]) ++moved;
        }
        for (uint256 i; i < N_OPT; ++i) {
            if (vm.load(address(markets), bytes32(_optBase(0) + i)) != o0[i]) ++moved;
        }
        assertTrue(
            moved != 0, "precondition: finalizing really wrote state; the diff is not comparing two untouched sides"
        );
        assertTrue(markets.optionView(mid, 0).finalized, "precondition: option 0 finalized");
    }

    // ===== Both artifacts run the same write path and must end slot-for-slot identical =====

    /// `finalizeOption` leaves the same storage, slot for slot, on both artifacts
    /// (the final T_acc locked at expiry, WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
    ///
    /// The assertions are on storage, not on return values: finalizing returns nothing; its entire effect is those
    /// slots (`o.T`, `o.fin`, `m.tG`, `m.G`, `m.finalizedCount`, `m.dTotal`, `m.pprom`).
    ///
    /// On failure `firstDiff` reports the first slot that differs: the least useful failure a differential test can
    /// give is "the two sides differ" without saying where.
    function test_finalizeOption_is_slot_identical_across_backends() public {
        vm.warp(uint256(END) + 1);
        markets.finalizeOption(mid, 0);
        IMarkets(split).finalizeOption(mid, 0);

        assertEq(
            firstDiff(address(markets), split, _mktBase(), N_MKT),
            type(uint256).max,
            "after finalizing on both artifacts, the market record must be slot-for-slot identical"
        );
        assertEq(
            firstDiff(address(markets), split, _optBase(0), N_OPT),
            type(uint256).max,
            "after finalizing on both artifacts, the finalized option must be slot-for-slot identical"
        );
    }

    /// Still slot-for-slot identical after finalizing two options (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
    /// Kept apart from `test_finalizeOption_is_slot_identical_across_backends`: the second finalize adds to `dTotal` /
    /// `pprom` and takes `finalizedCount` to 2, a different branch combination from the first (`m.tG` already equals
    /// `en`, so `_syncGlobal` is a no-op).
    function test_finalizeOption_twice_is_slot_identical_across_backends() public {
        vm.warp(uint256(END) + 1);
        markets.finalizeOption(mid, 0);
        markets.finalizeOption(mid, 1);
        IMarkets(split).finalizeOption(mid, 0);
        IMarkets(split).finalizeOption(mid, 1);

        assertEq(
            firstDiff(address(markets), split, _mktBase(), N_MKT),
            type(uint256).max,
            "after finalizing two options, the market record must be slot-for-slot identical"
        );
        for (uint8 i; i < 2; ++i) {
            assertEq(
                firstDiff(address(markets), split, _optBase(i), N_OPT),
                type(uint256).max,
                "after finalizing two options, each option must be slot-for-slot identical"
            );
        }
    }

    /// Negative control: the diff does not report "identical" for everything.
    /// Only the legacy side finalizes and the split is left alone; the slots must differ.
    /// Without this test, the two tests above could pass only because `firstDiff` always returns max (wrong slots
    /// compared, or nothing compared at all).
    function test_control_one_sided_finalize_must_differ() public {
        vm.warp(uint256(END) + 1);
        markets.finalizeOption(mid, 0);
        assertTrue(
            firstDiff(address(markets), split, _optBase(0), N_OPT) != type(uint256).max,
            "negative control: a one-sided finalize must show a diff, otherwise the two tests above prove nothing"
        );
    }

    // ===== `buyIn`: the second write path =====
    //
    // `buyIn` needs `IUnrigToken.reserve` (minting right) and `Converter.pull` (`msg.sender == MARKETS`).
    //
    // Both authorizations are real; nothing is mocked:
    //   - minting right: `unrig.registerMinter(split)` through the owner's real entry point, effective after
    //     `_REG_DELAY`;
    //   - `Converter`: the split gets `conv2`, built from the same source, whose `_MARKETS` points at the split.
    //     Each is a constructor argument of the other, solved by nonce prediction (pinned by
    //     `assertEq(a, at, …)` in `_deploySplit`).
    // So both sides make real calls under real authorizations, which is what makes the diff meaningful.

    /// Precondition: the split holds real authorizations, not checks it was let past.
    function test_premise_split_has_real_authorizations() public view {
        assertEq(conv2.MARKETS(), split, "conv2's MARKETS is the split itself");
        assertTrue(address(conv2) != address(conv), "a separate instance, not the same one");
        (bool registered,,, bool effective,) = unrig.minterStatus(split);
        assertTrue(registered, "split is registered as a minter");
        assertTrue(effective, "and already effective (_REG_DELAY has passed)");
    }

    /// `buyIn` leaves the same storage, slot for slot, on both artifacts.
    ///
    /// This is the second write path actually executed on the via-IR artifact, and the heaviest: it advances both
    /// accumulators, writes three levels of records (market / option / position) and computes the $UNRIG reservation.
    function test_buyIn_is_slot_identical_across_backends() public {
        assertEq(
            vm.load(address(markets), bytes32(_posBase(DAVE, 2, 0))),
            bytes32(0),
            "precondition: this position key is empty on the unsplit side"
        );
        assertEq(vm.load(split, bytes32(_posBase(DAVE, 2, 0))), bytes32(0), "precondition: split side empty too");

        _buyInBothSides(); // two buys 5 days apart: only the second has `tv > 0`, so `aT` is nonzero

        assertEq(
            firstDiff(address(markets), split, _mktBase(), N_MKT),
            type(uint256).max,
            "market level slot-for-slot identical (incl. totalPrincipal, reserved, both accumulators)"
        );
        for (uint8 i; i < 3; ++i) {
            assertEq(
                firstDiff(address(markets), split, _optBase(i), N_OPT),
                type(uint256).max,
                "option level slot-for-slot identical"
            );
        }
        assertEq(
            firstDiff(address(markets), split, _posBase(DAVE, 2, 0), N_POS),
            type(uint256).max,
            "position level slot-for-slot identical (principal and entry snapshot)"
        );
    }

    /// Negative control: buying on one side only must show a diff.
    ///
    /// Without this test, the `firstDiff == max` results above could just mean the wrong slots were compared or
    /// neither side wrote anything, and `test_buyIn_is_slot_identical_across_backends` would prove nothing.
    function test_control_one_sided_buyIn_must_differ() public {
        vm.prank(DAVE);
        markets.buyIn(mid, 2, BUY_DAVE, address(0), PayIn.STABLE);

        assertTrue(
            firstDiff(address(markets), split, _mktBase(), N_MKT) != type(uint256).max,
            "changing one side only must show a diff, otherwise the identity assertions above prove nothing"
        );
    }

    // ===== `exit`: the third write path =====
    //
    // `exit` makes two external calls: `IUnrigToken.release` (needs the minting right; the split is a real minter
    // and already called `reserve` in the `buyIn` step, so `held` covers it) and `_exitPay` → `PayoutLib.pay`.
    // With `PayOut(false, false)` the latter sends directly from the contract and never enters the Converter, so
    // this path does not even use conv2. Again, nothing is mocked.

    /// Both sides buy twice, 5 days apart: the shared setup of the `exit` tests.
    ///
    /// Why two buys: in `MarketsSplit._buyInWrite`, `uint256 aT = amount * tv;` uses `tv`, the option's `T` at the
    /// moment of the buy. If every buy were the first on its option (BOB→0, CAROL→1, DAVE→2), `tv` would always be 0
    /// ⟹ `aT` always 0 ⟹ `q.D` always 0. Knock-on effect: the `d` in `dn = fullMulDiv(d, pp − h, pp)` at exit
    /// would also always be 0.
    ///
    /// The second buy makes `tv > 0`, so these two nontrivial computations (the final T_acc, and principal × risk
    /// duration integral; WP Ch.1, "1.1 Risk Duration Integral (T_acc)") are actually executed.
    function _buyInBothSides() private {
        vm.prank(DAVE);
        markets.buyIn(mid, 2, BUY_DAVE, address(0), PayIn.STABLE);
        vm.prank(DAVE);
        IMarkets(split).buyIn(mid, 2, BUY_DAVE, address(0), PayIn.STABLE);

        vm.warp(block.timestamp + 5 days); // let option 2's T actually advance (still inside [START, END))

        vm.prank(DAVE);
        markets.buyIn(mid, 2, BUY_DAVE, address(0), PayIn.STABLE);
        vm.prank(DAVE);
        IMarkets(split).buyIn(mid, 2, BUY_DAVE, address(0), PayIn.STABLE);
    }

    // ===== Precondition: the fixture must not degenerate into comparing two zeros =====
    //
    // Differential tests have a failure mode of their own: slots that are zero on both sides always compare equal.
    // The negative control ("change one side only, the diff must show it") does not guard against this: it proves
    // the harness can see a difference, not that the value this path writes is nonzero.
    //
    // If every buy were the first on its option (BOB→0, CAROL→1, DAVE→2), then at buy time `tv = o.T` would always
    // be 0 ⟹ `aT = amount · tv` always 0 ⟹ the position's `q.D` (slot +1) and the option's `o.D` (slot +3)
    // stay zero throughout. The entry-snapshot arithmetic (WP Ch.1, "1.1 Risk Duration Integral (T_acc)") would
    // then never be exercised by these diffs.
    //
    // The two tests below turn "the fixture happens to be good enough" into "a fixture that is not good enough fails".

    /// Precondition: the entry snapshot is actually recorded (`aT` nonzero). Pinned on both sides, since each side
    /// ran `buyIn` itself.
    function test_premise_fixture_makes_the_entry_snapshot_nonzero() public {
        _buyInBothSides();
        uint256 qD = _posBase(DAVE, 2, 0) + 1; // slot +1 = q.D
        uint256 oD = _optBase(2) + 3; // slot +3 = o.D

        assertTrue(
            uint256(vm.load(address(markets), bytes32(qD))) != 0,
            "precondition: legacy position D nonzero; otherwise aT is always 0 and the entry snapshot math never runs"
        );
        assertTrue(uint256(vm.load(split, bytes32(qD))) != 0, "precondition: split position D nonzero");
        assertTrue(uint256(vm.load(address(markets), bytes32(oD))) != 0, "precondition: legacy option D nonzero");
        assertTrue(uint256(vm.load(split, bytes32(oD))) != 0, "precondition: split option D nonzero");
    }

    /// Precondition: exit actually scales D down proportionally.
    /// Pinning "nonzero" is not enough: if `D` is nonzero but exit leaves it unchanged, an implementation that keeps
    /// `d` instead of computing `fullMulDiv(d, pp − h, pp)` would still go unnoticed. What must be pinned is that this
    /// step changes `D` and does not take it to zero.
    function test_premise_exit_actually_shrinks_the_entry_snapshot() public {
        _buyInBothSides();
        uint256 qD = _posBase(DAVE, 2, 0) + 1;
        uint256 d0 = uint256(vm.load(address(markets), bytes32(qD)));
        assertTrue(d0 != 0, "precondition: position D nonzero before exit");

        vm.prank(DAVE);
        markets.exit(mid, 2, 0, BUY_DAVE / 2, 0, PayOut(false, false));
        vm.prank(DAVE);
        IMarkets(split).exit(mid, 2, 0, BUY_DAVE / 2, 0, PayOut(false, false));

        uint256 d1 = uint256(vm.load(address(markets), bytes32(qD)));
        assertTrue(
            d1 != d0, "precondition: exit really shrank D; otherwise the proportional scaling cannot be observed"
        );
        assertTrue(d1 != 0, "precondition: still nonzero afterwards (partial exit, not a full one)");
        assertEq(uint256(vm.load(split, bytes32(qD))), d1, "both sides scale D to the same value");
    }

    /// `exit` leaves the same storage, slot for slot, on both artifacts.
    ///
    /// Exit uses continuous-integral pricing (WP Ch.1, "1.2 Early Exit and Penalty Pricing":
    /// net proceeds = h − B·ln(M/(M−h))), the heaviest math in the system; the via-IR artifact computing the same
    /// numbers is what makes that artifact trustworthy.
    function test_exit_is_slot_identical_across_backends() public {
        _buyInBothSides();
        uint256 half = BUY_DAVE / 2;

        vm.prank(DAVE);
        markets.exit(mid, 2, 0, half, 0, PayOut(false, false));
        vm.prank(DAVE);
        IMarkets(split).exit(mid, 2, 0, half, 0, PayOut(false, false));

        assertEq(
            firstDiff(address(markets), split, _mktBase(), N_MKT),
            type(uint256).max,
            "market level slot-for-slot identical (incl. penalty pool and both accumulators)"
        );
        for (uint8 i; i < 3; ++i) {
            assertEq(
                firstDiff(address(markets), split, _optBase(i), N_OPT),
                type(uint256).max,
                "option level slot-for-slot identical"
            );
        }
        assertEq(
            firstDiff(address(markets), split, _posBase(DAVE, 2, 0), N_POS),
            type(uint256).max,
            "position level slot-for-slot identical (remaining principal scaled proportionally)"
        );
    }

    /// Negative control: exiting on one side only must show a diff.
    function test_control_one_sided_exit_must_differ() public {
        _buyInBothSides();
        assertEq(
            firstDiff(address(markets), split, _mktBase(), N_MKT),
            type(uint256).max,
            "precondition: still identical after the buys"
        );

        vm.prank(DAVE);
        markets.exit(mid, 2, 0, BUY_DAVE / 2, 0, PayOut(false, false));

        assertTrue(
            firstDiff(address(markets), split, _mktBase(), N_MKT) != type(uint256).max,
            "exiting on one side only must show a diff"
        );
    }

    // ===== `applySettlement` and `payClaims`: the last two write paths =====
    //
    // The caller checks of both come from constructor arguments (`SETTLEMENT` / `CLAIMS`; the split gets the same
    // real Settlement address for both), so a prank is enough; it is the real address, not a mock.
    // `applySettlement` calls `IUnrigToken.releaseAndMint` when `m.reserved != 0`; the split already called `reserve`
    // in the `buyIn` step, so `held` covers it.
    // `payClaims` pays the UNRIG leg out of the contract; with `PayOut(false,false)` the stable leg is sent directly.

    function _zeroOrder() private pure returns (SettleOrder memory) {
        return SettleOrder(0, 0, 0, 0, 0, 0, 0, 0);
    }

    /// `applySettlement` leaves the same storage, slot for slot, on both artifacts.
    ///
    /// It writes the settlement layer of the records (the market is settled, what each pool paid, what went into the
    /// $UNRIG pool), zeroes `reserved` and returns the surplus reservation to the token ledger
    /// (WP Ch.6, "Total Supply and Issuance").
    function test_applySettlement_is_slot_identical_across_backends() public {
        _buyInBothSides();

        vm.prank(address(settlement));
        markets.applySettlement(mid, _zeroOrder());
        vm.prank(address(settlement));
        IMarkets(split).applySettlement(mid, _zeroOrder());

        assertEq(
            firstDiff(address(markets), split, _mktBase(), N_MKT),
            type(uint256).max,
            "market level slot-for-slot identical (applied / reserved zeroed / unrigIn / both Paid counters)"
        );
        for (uint8 i; i < 3; ++i) {
            assertEq(
                firstDiff(address(markets), split, _optBase(i), N_OPT),
                type(uint256).max,
                "option level slot-for-slot identical"
            );
        }
    }

    /// Negative control: settling on one side only must show a diff.
    function test_control_one_sided_applySettlement_must_differ() public {
        _buyInBothSides();
        vm.prank(address(settlement));
        markets.applySettlement(mid, _zeroOrder());

        assertTrue(
            firstDiff(address(markets), split, _mktBase(), N_MKT) != type(uint256).max,
            "settling on one side only must show a diff"
        );
    }

    // ===== earlyIn starts at byte 20 of M2 =====

    /// Settlement with minting: both artifacts call EarlyRewards.allocate, which writes this market's Early Rewards
    /// into the top 96 bits of M2.
    /// MarketsSplit has no marketView (the structured views live in Lens); both sides hold identical state, so the
    /// reservation is read from Markets.
    function _orderWithMint() private view returns (SettleOrder memory o) {
        uint256 r = IMarkets(address(markets)).marketView(mid).reserved;
        o.mintVault = r / 2;
        o.mintTreasury = r / 8;
    }

    /// Settlement with protocol fees is slot-for-slot identical on both artifacts: `stake`, `treasury` and
    /// `zeroWinnerRest` are all nonzero, and the sum accumulated into optionPoolPaid must match.
    /// With an all-zero order, a wrong term in `optionPoolPaid_` (added twice or left out) would go unnoticed.
    function test_applySettlement_with_fee_is_slot_identical_across_backends() public {
        _buyInBothSides();
        SettleOrder memory o = _orderWithMint();
        o.stake = 3e18;
        o.treasury = 2e18;
        o.zeroWinnerRest = 1e18;
        vm.prank(address(settlement));
        markets.applySettlement(mid, o);
        vm.prank(address(settlement));
        IMarkets(split).applySettlement(mid, o);
        uint256 m10 = uint256(vm.load(split, bytes32(_mktBase() + 10)));
        assertEq(m10 & type(uint128).max, 6e18, "split optionPoolPaid = 3 + 2 + 1");
        assertEq(
            firstDiff(address(markets), split, _mktBase(), N_MKT),
            type(uint256).max,
            "with fees: market level slot-for-slot identical (optionPoolPaid / bondPaid / unrigIn / earlyIn)"
        );
    }

    /// Pins the M2 layout: the six other fields in the low 160 bits keep their offsets (textLength 0, chunkCount 32,
    /// createdAt 40, bondEntries 80, usedCount 144, finalizedCount 152); earlyIn takes 96 bits from bit 160; both
    /// artifacts are slot-for-slot identical
    function test_layout_and_earlyIn_slot_identical_across_backends() public {
        _buyInBothSides();
        SettleOrder memory oA = _orderWithMint();
        SettleOrder memory oB = oA;
        assertTrue(oA.mintVault > 0, "precondition: there is minting");
        vm.prank(address(settlement));
        markets.applySettlement(mid, oA);
        vm.prank(address(settlement));
        IMarkets(split).applySettlement(mid, oB);

        uint256 want = oA.mintVault * 625 / 100; // both far below the 1B early-stage line ⟹ participants' share × 6.25
        uint256 rawA = uint256(vm.load(address(markets), bytes32(_mktBase() + 2)));
        uint256 rawB = uint256(vm.load(split, bytes32(_mktBase() + 2)));
        assertEq(rawA >> 160, want, "Markets: earlyIn starts at bit 160 of M2");
        assertEq(rawB >> 160, want, "MarketsSplit: earlyIn starts at bit 160 of M2");
        // the six fields in the low 160 bits match the view one by one (offsets not moved)
        assertEq(rawA & 0xFFFFFFFF, IMarkets(address(markets)).marketView(mid).textLength, "textLength @0");
        assertEq((rawA >> 40) & 0xFFFFFFFFFF, IMarkets(address(markets)).marketView(mid).createdAt, "createdAt @40");
        assertEq(
            (rawA >> 80) & 0xFFFFFFFFFFFFFFFF, IMarkets(address(markets)).marketView(mid).bondEntries, "bondEntries @80"
        );
        assertEq((rawA >> 144) & 0xFF, IMarkets(address(markets)).marketView(mid).usedCount, "usedCount @144");
        assertEq((rawA >> 152) & 0xFF, IMarkets(address(markets)).marketView(mid).finalizedCount, "finalizedCount @152");
        assertEq(
            IMarkets(split).claimInputs(mid, DAVE, 0, 2, 0).earlyIn,
            want,
            "earlyIn returned by the view matches the slot"
        );
        assertEq(
            firstDiff(address(markets), split, _mktBase(), N_MKT),
            type(uint256).max,
            "settlement with minting: market level slot-for-slot identical (incl. earlyIn)"
        );
    }

    /// After settlement, writing M2 of the same market again (finalizeOption bumps finalizedCount) leaves earlyIn
    /// unchanged
    function test_finalize_after_settlement_keeps_earlyIn_both_backends() public {
        _buyInBothSides();
        SettleOrder memory o = _orderWithMint();
        vm.prank(address(settlement));
        markets.applySettlement(mid, o);
        vm.prank(address(settlement));
        IMarkets(split).applySettlement(mid, o);
        uint256 beforeA = uint256(vm.load(address(markets), bytes32(_mktBase() + 2)));
        uint256 beforeB = uint256(vm.load(split, bytes32(_mktBase() + 2)));
        assertTrue(beforeA >> 160 != 0, "precondition: earlyIn nonzero");

        vm.warp(uint256(END) + 1);
        markets.finalizeOption(mid, 2);
        IMarkets(split).finalizeOption(mid, 2);

        uint256 afterA = uint256(vm.load(address(markets), bytes32(_mktBase() + 2)));
        uint256 afterB = uint256(vm.load(split, bytes32(_mktBase() + 2)));
        assertEq(afterA >> 160, beforeA >> 160, "Markets: earlyIn unchanged");
        assertEq(afterB >> 160, beforeB >> 160, "MarketsSplit: earlyIn unchanged");
        assertEq((afterA >> 152) & 0xFF, ((beforeA >> 152) & 0xFF) + 1, "only finalizedCount goes up by 1");
        assertEq(afterA & ((uint256(1) << 152) - 1), beforeA & ((uint256(1) << 152) - 1), "other fields unchanged");
        assertEq(
            afterB & ((uint256(1) << 152) - 1), beforeB & ((uint256(1) << 152) - 1), "split: other fields unchanged"
        );
    }

    /// Both sides buy and settle: the shared setup of the two `payClaims` tests.
    function _settleBothSides() private {
        _buyInBothSides();
        vm.prank(address(settlement));
        markets.applySettlement(mid, _zeroOrder());
        vm.prank(address(settlement));
        IMarkets(split).applySettlement(mid, _zeroOrder());
    }

    /// `payClaims` leaves the same storage, slot for slot, on both artifacts; this is the last write path.
    ///
    /// It is the system's only payout entry point (the role → pool → asset mapping in `Markets.payClaims`).
    /// This test pays from the option pool; with `PayOut(false, false)` the stable leg is sent directly from the
    /// contract and does not enter the Converter.
    function test_payClaims_is_slot_identical_across_backends() public {
        _settleBothSides();

        Debit[] memory d = new Debit[](1);
        d[0] = Debit(mid, 1, 10e18); // role 1 = TRADER → option pool

        vm.prank(address(settlement));
        markets.payClaims(DAVE, d, PayOut(false, false));
        vm.prank(address(settlement));
        IMarkets(split).payClaims(DAVE, d, PayOut(false, false));

        assertEq(
            firstDiff(address(markets), split, _mktBase(), N_MKT),
            type(uint256).max,
            "market level slot-for-slot identical (accumulated optionPoolPaid)"
        );
        for (uint8 i; i < 3; ++i) {
            assertEq(
                firstDiff(address(markets), split, _optBase(i), N_OPT),
                type(uint256).max,
                "option level slot-for-slot identical"
            );
        }
    }

    /// Negative control: paying on one side only must show a diff.
    function test_control_one_sided_payClaims_must_differ() public {
        _settleBothSides();
        assertEq(
            firstDiff(address(markets), split, _mktBase(), N_MKT),
            type(uint256).max,
            "precondition: still identical after settlement"
        );

        Debit[] memory d = new Debit[](1);
        d[0] = Debit(mid, 1, 10e18);
        vm.prank(address(settlement));
        markets.payClaims(DAVE, d, PayOut(false, false));

        assertTrue(
            firstDiff(address(markets), split, _mktBase(), N_MKT) != type(uint256).max,
            "paying on one side only must show a diff"
        );
    }

    // ===== Entry guards, each tested on the deployed artifact =====
    //
    // These are guard assertions, not diffs: a diff shows the two artifacts compute the same thing; a guard
    // assertion shows the guard really blocks on the artifact that gets deployed. Neither replaces the other.

    function _buyInOnSplit() private {
        vm.prank(DAVE);
        IMarkets(split).buyIn(mid, 2, BUY_DAVE, address(0), PayIn.STABLE);
    }

    /// `_buyInGuard::InvalidOption`: option index out of range.
    ///
    /// Load-bearing: `_buyInWrite` sets `used` / `usedCount` without checking `i < n`, while `finalizeOption` does
    /// check ⟹ an out-of-range option could never be finalized ⟹ `finalizedReady` would never become true.
    function test_split_buy_in_guard_invalid_option() public {
        vm.prank(DAVE);
        vm.expectRevert(abi.encodeWithSignature("InvalidOption()"));
        IMarkets(split).buyIn(mid, 3, BUY_DAVE, address(0), PayIn.STABLE); // n = 3 ⟹ valid options are 0/1/2
    }

    /// `_buyInGuard::MarketNotActive`: no buy-ins after market expiry (WP Ch.1, "1.1 Risk Duration Integral (T_acc)";
    /// WP Ch.1, "1.2 Early Exit and Penalty Pricing").
    function test_split_buy_in_guard_market_not_active() public {
        vm.warp(uint256(END) + 1);
        vm.prank(DAVE);
        vm.expectRevert(abi.encodeWithSignature("MarketNotActive(uint256,uint40,uint40)", mid, START, END));
        IMarkets(split).buyIn(mid, 2, BUY_DAVE, address(0), PayIn.STABLE);
    }

    /// `_buyInGuard::ZeroAmount`: zero-amount buy-in.
    function test_split_buy_in_guard_zero_amount() public {
        vm.prank(DAVE);
        vm.expectRevert(abi.encodeWithSignature("ZeroAmount()"));
        IMarkets(split).buyIn(mid, 2, 0, address(0), PayIn.STABLE);
    }

    /// `_exitGuard::MarketEnded`: no exits after market expiry.
    ///
    /// Impact: `_exitAdvance` does not clamp time and relies on this guard; without it, the locked final `T` would be
    /// corrupted (WP Ch.1, "1.1 Risk Duration Integral (T_acc)").
    function test_split_exit_guard_market_ended() public {
        _buyInOnSplit();
        vm.warp(uint256(END) + 1);
        vm.prank(DAVE);
        vm.expectRevert(abi.encodeWithSignature("MarketEnded(uint256,uint40)", mid, END));
        IMarkets(split).exit(mid, 2, 0, BUY_DAVE / 2, 0, PayOut(false, false));
    }
}
