// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {Lens} from "../../src/Lens.sol";
import {PositionInfo, PositionKey} from "../../src/interfaces/LensTypes.sol";
import {
    PayIn,
    PayOut,
    ClaimItem,
    ItemKind,
    ItemResult,
    ItemStatus,
    Receipt,
    PreviewBlock,
    BlockReason,
    Status,
    Mode,
    SettleRecord
} from "../../src/interfaces/UnrigTypes.sol";

/// Position keys `b = pid ≠ 0`: the write side `positionClaimed` and the read side `positionsByKeys`.
///
/// A position key is the triple `(user, option, pid)`: one user on the same winning option has one key, and
/// one item, per promoter attribution they used, and each item is claimed and marked on its own. Claim bits
/// therefore live in two tables: the `b == 0` key uses bit 1 of `claimed[mid][user]`, and a `b == pid ≠ 0` key
/// uses `positionClaimed[mid][user][pid]`.
///
/// Three things can go wrong, and all of them only show up when one user holds several keys:
///   (1) `Settlement._mark` also writes `claimed |= 1` in its `else` branch: claiming a promoted key marks the
///       no-promoter key as claimed too, and that key's principal and profit can never be claimed;
///   (2) the already-claimed check in `Settlement._owed` looks only at `claimed & 1`: a promoted key can be
///       claimed again and is paid twice;
///   (3) `Lens.positionsByKeys` does not fill in `claimed`: the frontend shows a claimed key as unclaimed, and
///       the user keeps sending transactions that bounce with `ALREADY_CLAIMED`, wasting gas.
///
/// Non-degenerate fixture: it must produce both claimed and unclaimed keys, otherwise `claimed` is always false
/// and every assertion on it is `false == false`; the four keys' weights must also be pairwise distinct, or
/// paying per key is invisible in `0 == 0`. Both are pinned as precondition assertions in the tests.
///
/// Expected values: POSITION items in OPTION mode are recomputed independently in the test,
///   `principal = posPrincipal`, `profit = ⌊weight·D / Gw⌋`, `unrig = ⌊weight·uB / Gw⌋`,
/// with inputs from Markets' `positionView` / `settleInputs` and `record`; the test never reads back a number
/// Settlement computed itself.
contract ClaimKeysTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant DAVE = address(0xDA7E);
    address constant P1 = address(0x9201);
    address constant P2 = address(0x9202);
    address constant P3 = address(0x9203);

    uint256 constant T0 = 1_700_000_000;
    /// A pid never registered in Admin: `claimInputs` reads all zeros and the key is treated as owing nothing
    uint32 constant GHOST_PID = 777_777;

    uint40 START;
    uint40 END;
    uint256 mid;
    uint32 pid1;
    uint32 pid2;
    uint32 pid3;
    Lens lens;

    /// Balance changes and item results of one claim (packed into a struct for the legacy codegen's 16-slot
    /// stack limit)
    struct Delta {
        uint256 stable;
        uint256 unrig;
        uint8 status;
        uint256 resStable;
        uint256 resUnrig;
    }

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

        vm.prank(P1);
        admin.registerPromoter();
        vm.prank(P2);
        admin.registerPromoter();
        vm.prank(P3);
        admin.registerPromoter();
        pid1 = admin.promoterId(P1);
        pid2 = admin.promoterId(P2);
        pid3 = admin.promoterId(P3);

        START = uint40(T0);
        END = uint40(T0 + 30 days);
        mid = createMarket(CREATOR, 0, START, END, 4);

        // BOB opens four keys on the same option 0: no promoter, P1, P2, P3.
        // Amounts and times are deliberately uneven so the four weights are pairwise distinct (pinned by a
        // precondition assertion below).
        vm.warp(T0 + 1 hours + 7);
        vm.prank(BOB);
        markets.buyIn(mid, 0, 1_000e18, address(0), PayIn.STABLE);
        vm.warp(T0 + 2 hours + 11);
        vm.prank(BOB);
        markets.buyIn(mid, 0, 1_500e18 + 3, P1, PayIn.STABLE);
        vm.warp(T0 + 5 hours + 13);
        vm.prank(BOB);
        markets.buyIn(mid, 0, 700e18 + 5, P2, PayIn.STABLE);
        vm.warp(T0 + 6 hours + 17);
        vm.prank(BOB);
        markets.buyIn(mid, 0, 900e18, P3, PayIn.STABLE);

        // The same pid under another user is a separate key: claim bits are keyed by (mid, user, pid)
        vm.warp(T0 + 9 hours);
        vm.prank(DAVE);
        markets.buyIn(mid, 0, 2_000e18, P1, PayIn.STABLE);

        // Both options need buy-ins: with one side only, profit = gross − wPrincipal = 0, D and uB are 0,
        // and the weight-proportional assertions degenerate to 0 == 0
        vm.warp(T0 + 11 hours);
        vm.prank(CAROL);
        markets.buyIn(mid, 1, 6_000e18, address(0), PayIn.STABLE);

        // Fully exit the P3 key: a key that exists but is empty (P == 0).
        // `positionsByKeys` must still return an item for it.
        vm.warp(T0 + 3 days);
        vm.prank(BOB);
        markets.exit(mid, 0, pid3, 900e18, 0, PayOut(false, false));

        lens = _deployLens();
    }

    /// The constructor checks only three cross-references; the rest is filled from `Live`'s address ring.
    function _deployLens() internal returns (Lens l) {
        Lens.LensArgs memory a;
        a.token = address(unrig);
        a.admin = address(admin);
        a.markets = address(markets);
        a.factory = address(factory);
        a.settlement = address(settlement);
        a.claims = address(settlement); // single-contract layout: same contract
        a.outcome = address(outcome);
        a.voting = address(voting);
        a.staking = address(staking);
        a.stakeLedger = address(staking);
        a.oracle = address(oracle);
        a.converter = address(conv);
        a.umaAdapter0 = address(uma);
        a.lensMarkets = address(0); // 0 = points to itself
        a.lensStake = address(0);
        a.minterIndex = 0;
        l = new Lens(a);
    }

    // ===== Shared actions =====

    /// Lock on option 0 (the creator reports within 12 hours, no challenge)
    function _lock() internal {
        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        outcome.report(mid, 0, PayIn.STABLE);
        vm.warp(uint256(END) + 14 hours);
        (uint8 st,,,) = outcome.resolution(mid);
        assertEq(uint256(st), uint256(uint8(Status.LOCKED)), "precondition: locked on option 0");
    }

    /// Call `settle` explicitly so the record can be read before any claim, as input to the expected values
    function _settleNow() internal {
        settlement.settle(mid);
        (SettleRecord memory r,,) = settlement.record(mid);
        assertEq(uint256(r.mode), uint256(uint8(Mode.OPTION)), "precondition: OPTION mode");
        assertEq(uint256(r.w), 0, "precondition: the winner is option 0");
    }

    function _item(uint8 kind, uint256 a, uint256 b) internal view returns (ClaimItem[] memory it) {
        it = new ClaimItem[](1);
        it[0] = ClaimItem(kind, mid, a, b);
    }

    /// Claims a batch; returns the balance changes and the status and amounts of item 0
    function _claim(address who, ClaimItem[] memory items) internal returns (Delta memory d) {
        uint256 s0 = stable.balanceOf(who);
        uint256 u0 = unrig.balanceOf(who);
        vm.prank(who);
        (ItemResult[] memory rs,) = settlement.claim(items, PayOut(false, false));
        d.stable = stable.balanceOf(who) - s0;
        d.unrig = unrig.balanceOf(who) - u0;
        d.status = rs[0].status;
        d.resStable = rs[0].stableAmt;
        d.resUnrig = rs[0].unrigAmt;
    }

    function _claimPosition(address who, uint256 b) internal returns (Delta memory) {
        return _claim(who, _item(uint8(ItemKind.POSITION), 0, b));
    }

    /// The POSITION / OPTION formula, recomputed independently in the test (no expected value is read back
    /// from the implementation under test)
    function _expectPosition(address who, uint32 pid) internal view returns (uint256 wantStable, uint256 wantUnrig) {
        PositionInfo memory p = markets.positionView(mid, who, 0, pid);
        (SettleRecord memory r,,) = settlement.record(mid);
        // Precondition: at this fixture's magnitudes multiply-then-divide does not overflow, so the test can
        // recompute with plain division and needs no 512-bit mulDiv of its own (one more implementation to verify)
        assertTrue(r.D == 0 || p.profitWeight <= type(uint256).max / r.D, unicode"precondition: weight × D fits");
        assertTrue(r.uB == 0 || p.profitWeight <= type(uint256).max / r.uB, unicode"precondition: weight × uB fits");
        wantStable = p.P + (r.Gw == 0 ? 0 : (p.profitWeight * r.D) / r.Gw);
        wantUnrig = r.Gw == 0 ? 0 : (p.profitWeight * r.uB) / r.Gw;
    }

    // ===== 1. Three keys, each PAID once, both legs asserted =====

    /// Three keys (`b = 0`, `b = pid1`, `b = pid2`) are each claimed once; the stable and unrig legs match to
    /// the wei.
    ///
    /// Checking stable alone is not enough: the `TRADER_UNRIG` leg draws on a different pool (`unrigIn`) under a
    /// different role; without it, deleting the whole `o.d2` debit in `_owed` would go unnoticed.
    function test_three_keys_each_paid_once_on_both_legs() public {
        _lock();
        _settleNow();

        (SettleRecord memory r,,) = settlement.record(mid);
        assertTrue(r.Gw > 0, "precondition: winner weight nonzero (otherwise the weight split is moot)");
        assertTrue(r.D > 0, "precondition: distributable profit nonzero (needs buy-ins on both sides)");
        assertTrue(r.uB > 0, "precondition: the traders' $UNRIG share is nonzero");

        // The three keys' weights are pairwise distinct: otherwise paying per key is invisible in 0 == 0
        uint256 w0 = markets.positionView(mid, BOB, 0, 0).profitWeight;
        uint256 w1 = markets.positionView(mid, BOB, 0, pid1).profitWeight;
        uint256 w2 = markets.positionView(mid, BOB, 0, pid2).profitWeight;
        assertTrue(w0 > 0 && w1 > 0 && w2 > 0, "precondition: all three keys have weight");
        assertTrue(w0 != w1 && w1 != w2 && w0 != w2, "precondition: the three keys' weights are pairwise distinct");

        uint256 sumStable;
        uint256 sumUnrig;
        for (uint256 k = 0; k < 3; ++k) {
            uint32 pid = k == 0 ? 0 : (k == 1 ? pid1 : pid2);
            (uint256 wantS, uint256 wantAt) = _expectPosition(BOB, pid);
            assertTrue(wantS > 0 && wantAt > 0, "precondition: this key really has something to claim");
            Delta memory d = _claimPosition(BOB, pid);
            assertEq(uint256(d.status), uint256(uint8(ItemStatus.PAID)), "this key PAID");
            assertEq(d.resStable, wantS, unicode"ItemResult stable leg = principal + ⌊weight·D/Gw⌋");
            assertEq(d.resUnrig, wantAt, unicode"ItemResult unrig leg = ⌊weight·uB/Gw⌋");
            assertEq(d.stable, wantS, "balance really received this much STABLE");
            assertEq(d.unrig, wantAt, "balance really received this much $UNRIG");
            sumStable += wantS;
            sumUnrig += wantAt;
        }

        // Claim bits: each table tracks its own
        assertTrue(settlement.positionClaimedOf(mid, BOB, 0), "the b = 0 key is claimed (reads bit 1 of claimed)");
        assertTrue(settlement.positionClaimedOf(mid, BOB, pid1), "pid1 claimed");
        assertTrue(settlement.positionClaimedOf(mid, BOB, pid2), "pid2 claimed");
        assertEq(
            uint256(settlement.claimedOf(mid, BOB)), 1, "only bit 1 is set; the bond and creator-fee bits are untouched"
        );

        // The same pid under another user is a different key and is untouched
        assertFalse(settlement.positionClaimedOf(mid, DAVE, pid1), "DAVE's pid1 key is independent of BOB's");
        assertTrue(sumStable > 0 && sumUnrig > 0, "(precondition: this test is not vacuous)");
    }

    /// Σ over keys of posWeight == Gw (exact).
    /// All keys on the winning option: BOB's four (including the emptied pid3) plus DAVE's one.
    function test_sum_of_key_weights_equals_Gw() public {
        _lock();
        _settleNow();
        (SettleRecord memory r,,) = settlement.record(mid);

        uint256 sum = markets.positionView(mid, BOB, 0, 0).profitWeight
            + markets.positionView(mid, BOB, 0, pid1).profitWeight
            + markets.positionView(mid, BOB, 0, pid2).profitWeight
            + markets.positionView(mid, BOB, 0, pid3).profitWeight
            + markets.positionView(mid, DAVE, 0, pid1).profitWeight;
        assertEq(sum, r.Gw, "sum of key weights on the winning option == Gw");
        assertEq(markets.positionView(mid, BOB, 0, pid3).profitWeight, 0, "the emptied key has weight 0");
        assertTrue(r.Gw > 0, "(precondition: Gw nonzero, so this is not 0 == 0)");
    }

    // ===== 2. Claim bits are set per key, not per user =====

    /// After the `b = pid1` key is claimed, the `b = 0` and `b = pid2` keys must still be unclaimed.
    ///
    /// If `_mark`'s `else` branch also writes `claimed |= 1`, the `b = 0` check fails at once: claiming a
    /// promoted key would lock away the no-promoter key's principal and profit for good.
    function test_marking_one_key_does_not_touch_the_others() public {
        _lock();
        _settleNow();

        Delta memory d = _claimPosition(BOB, pid1);
        assertEq(uint256(d.status), uint256(uint8(ItemStatus.PAID)), "pid1 PAID");

        assertTrue(settlement.positionClaimedOf(mid, BOB, pid1), "pid1 claimed");
        assertFalse(settlement.positionClaimedOf(mid, BOB, pid2), "pid2 still unclaimed");
        assertFalse(settlement.positionClaimedOf(mid, BOB, 0), "the b = 0 key still unclaimed");
        assertEq(uint256(settlement.claimedOf(mid, BOB)), 0, "bit 1 untouched");

        // Positive control: the other two keys can still be claimed, and each gets its own share
        (uint256 s0,) = _expectPosition(BOB, 0);
        (uint256 s2,) = _expectPosition(BOB, pid2);
        Delta memory d0 = _claimPosition(BOB, 0);
        Delta memory d2 = _claimPosition(BOB, pid2);
        assertEq(d0.stable, s0, "the b = 0 key gets its own share");
        assertEq(d2.stable, s2, "pid2 gets its own share");
        assertTrue(s0 != s2, "(precondition: the two shares differ)");
    }

    /// Claiming the same key twice = ALREADY_CLAIMED, no double payment.
    ///
    /// A batch whose items are all already claimed hits `NothingToClaim` first, so this test mixes in an
    /// unclaimed item; the all-claimed case is checked separately through `previewClaim` (preview never reverts).
    function test_second_claim_of_the_same_key_is_ALREADY_CLAIMED() public {
        _lock();
        _settleNow();
        _claimPosition(BOB, pid1);

        ClaimItem[] memory items = new ClaimItem[](2);
        items[0] = ClaimItem(uint8(ItemKind.POSITION), mid, 0, pid1); // already claimed
        items[1] = ClaimItem(uint8(ItemKind.POSITION), mid, 0, pid2); // unclaimed: batch avoids NothingToClaim
        (uint256 wantS2, uint256 wantU2) = _expectPosition(BOB, pid2);

        uint256 s0 = stable.balanceOf(BOB);
        uint256 u0 = unrig.balanceOf(BOB);
        vm.prank(BOB);
        (ItemResult[] memory rs, Receipt memory rc) = settlement.claim(items, PayOut(false, false));

        assertEq(uint256(rs[0].status), uint256(uint8(ItemStatus.ALREADY_CLAIMED)), "pid1 already claimed");
        assertEq(rs[0].stableAmt, 0, "already-claimed item: all amounts 0");
        assertEq(rs[0].ethAmt, 0, "already-claimed item: all amounts 0");
        assertEq(rs[0].unrigAmt, 0, "already-claimed item: all amounts 0");
        assertEq(uint256(rs[1].status), uint256(uint8(ItemStatus.PAID)), "pid2 PAID");
        assertEq(rs[1].stableAmt, wantS2, "pid2 gets its expected share");
        assertEq(rc.stableTotal, wantS2, "the batch pays only pid2's share (pid1 is not paid twice)");
        assertEq(rc.unrigTotal, wantU2, "same for the unrig leg");
        assertEq(stable.balanceOf(BOB) - s0, wantS2, "balance up by pid2's share only");
        assertEq(unrig.balanceOf(BOB) - u0, wantU2, "balance up by pid2's $UNRIG share only");

        // A batch of already-claimed items only: preview gives ALREADY_CLAIMED + NOTHING_TO_CLAIM, and the
        // claim itself reverts with NothingToClaim
        ClaimItem[] memory only1 = _item(uint8(ItemKind.POSITION), 0, pid1);
        (ItemResult[] memory prs,, PreviewBlock[] memory blks) =
            settlement.previewClaim(BOB, only1, PayOut(false, false));
        assertEq(uint256(prs[0].status), uint256(uint8(ItemStatus.ALREADY_CLAIMED)), "preview: already claimed");
        assertTrue(_hasBlock(blks, uint8(BlockReason.NOTHING_TO_CLAIM)), "preview reports NOTHING_TO_CLAIM");
        _assertReverts(
            BOB, only1, abi.encodeWithSignature("NothingToClaim()"), unicode"all already claimed → NothingToClaim"
        );
    }

    // ===== 3. Nonexistent keys: NOTHING_OWED and no bit set =====

    /// `b` set to a pid that was never registered, and to an emptied key: both can only be NOTHING_OWED, and
    /// neither may set a bit (if it did, the key could never be claimed later even if it came to hold funds).
    function test_unknown_and_emptied_keys_are_NOTHING_OWED_and_set_no_bit() public {
        _lock();
        _settleNow();

        ClaimItem[] memory items = new ClaimItem[](3);
        items[0] = ClaimItem(uint8(ItemKind.POSITION), mid, 0, GHOST_PID); // pid never registered
        items[1] = ClaimItem(uint8(ItemKind.POSITION), mid, 0, pid3); // key exists but is emptied
        items[2] = ClaimItem(uint8(ItemKind.POSITION), mid, 0, pid1); // one claimable item so the batch completes
        vm.prank(BOB);
        (ItemResult[] memory rs,) = settlement.claim(items, PayOut(false, false));

        assertEq(uint256(rs[0].status), uint256(uint8(ItemStatus.NOTHING_OWED)), "unknown pid: nothing owed");
        assertEq(uint256(rs[1].status), uint256(uint8(ItemStatus.NOTHING_OWED)), "emptied key: nothing owed");
        assertEq(uint256(rs[2].status), uint256(uint8(ItemStatus.PAID)), "(precondition: the batch did pay one item)");
        assertFalse(settlement.positionClaimedOf(mid, BOB, GHOST_PID), "unknown key sets no bit");
        assertFalse(settlement.positionClaimedOf(mid, BOB, pid3), "emptied key sets no bit");
        assertTrue(settlement.positionClaimedOf(mid, BOB, pid1), "only the key actually paid sets its bit");

        // Claiming either key alone: the whole call reverts with NothingToClaim.
        // Asserting only that balances did not move would not do: any other revert leaves them unchanged too.
        bytes memory want = abi.encodeWithSignature("NothingToClaim()");
        _assertReverts(BOB, _item(uint8(ItemKind.POSITION), 0, GHOST_PID), want, "unknown key claimed alone");
        _assertReverts(BOB, _item(uint8(ItemKind.POSITION), 0, pid3), want, "emptied key claimed alone");
    }

    // ===== 4. `_wellFormed`: which kinds may carry a and b =====

    /// Four well-formedness rules, each with its own checks:
    ///   `kind ≥ 5`; `kind ≠ POSITION` with `b ≠ 0`; `b ≥ 2³²`; `kind ≠ REFERRAL` with `a ≠ 0`.
    /// The first three each get a positive control (the same kind of item, made well-formed, is no longer
    /// `InvalidClaimItem`); otherwise a batch that always reverts would not show which rule stopped it.
    /// A counter at the end asserts that all nine checks actually ran.
    function test_wellFormed_rejects_misplaced_a_and_b() public {
        _lock();
        _settleNow();
        uint256 ran;

        // (1) kind ≥ 5
        ran += _assertInvalid(5, 0, 0, "kind = 5 is out of range");
        // (2) a kind other than POSITION with b
        ran += _assertInvalid(uint8(ItemKind.BOND), 0, 1, "BOND may not carry b");
        ran += _assertInvalid(uint8(ItemKind.CREATOR_FEE), 0, 1, "CREATOR_FEE may not carry b");
        ran += _assertInvalid(uint8(ItemKind.REFERRAL), 0, 1, "REFERRAL may not carry b");
        ran += _assertInvalid(uint8(ItemKind.CREATOR_BOND), 0, 1, "CREATOR_BOND may not carry b");
        // (3) b ≥ 2³² (POSITION included: the claim-bit table is keyed by uint32)
        ran += _assertInvalid(uint8(ItemKind.POSITION), 0, uint256(type(uint32).max) + 1, "b exceeds uint32");
        // (4) a kind other than REFERRAL with a
        ran += _assertInvalid(uint8(ItemKind.POSITION), 1, 0, "POSITION may not carry a");
        ran += _assertInvalid(uint8(ItemKind.BOND), 1, 0, "BOND may not carry a");
        ran += _assertInvalid(uint8(ItemKind.CREATOR_BOND), 1, 0, "CREATOR_BOND may not carry a");
        assertEq(ran, 9, "all nine checks actually ran");

        // Positive controls: the same kinds with a / b placed correctly are no longer InvalidClaimItem
        assertTrue(_isInvalidItem(uint8(ItemKind.POSITION), 0, pid1) == false, "POSITION with b is well-formed");
        assertTrue(_isInvalidItem(uint8(ItemKind.BOND), 0, 0) == false, "BOND without a or b is well-formed");
        assertTrue(
            _isInvalidItem(uint8(ItemKind.CREATOR_BOND), 0, 0) == false,
            "kind = 4 (CREATOR_BOND) without a or b is well-formed (off-by-one positive control)"
        );
        assertTrue(_isInvalidItem(uint8(ItemKind.REFERRAL), 2, 0) == false, "REFERRAL with a is well-formed");
        assertTrue(
            _isInvalidItem(uint8(ItemKind.POSITION), 0, uint256(type(uint32).max)) == false,
            "b = uint32 max is still well-formed (off-by-one positive control)"
        );

        // Preview side: a malformed item gives the INVALID_ITEM block instead of reverting
        (,, PreviewBlock[] memory blks) =
            settlement.previewClaim(BOB, _item(uint8(ItemKind.BOND), 0, 1), PayOut(false, false));
        assertTrue(_hasBlock(blks, uint8(BlockReason.INVALID_ITEM)), "preview gives INVALID_ITEM, no revert");
    }

    // ===== 5. Read side: Lens.positionsByKeys =====

    /// The returned array lines up with the input index by index (a fully exited key still takes a slot); every
    /// item equals `positionView` field for field except `claimed`, and `claimed` == `positionClaimedOf`; on the
    /// `pid == 0` key it also equals `claimedOf & 1` (two paths, one answer).
    ///
    /// This test must run with claimed and unclaimed keys mixed: only the `b = 0` and `pid1` keys are claimed,
    /// `pid2` is left unclaimed. Otherwise `claimed` is always false, and removing the `claimed` assignment in
    /// `Lens.positionsByKeys` would pass either way.
    function test_lens_positionsByKeys_aligns_and_fills_claimed() public {
        _lock();
        _settleNow();
        _claimPosition(BOB, 0);
        _claimPosition(BOB, pid1);

        PositionKey[] memory keys = new PositionKey[](6);
        keys[0] = PositionKey(0, 0); // claimed (bit 1 of claimed)
        keys[1] = PositionKey(0, pid1); // claimed (positionClaimed)
        keys[2] = PositionKey(0, pid2); // unclaimed
        keys[3] = PositionKey(0, pid3); // emptied: P == 0, still takes a slot
        keys[4] = PositionKey(0, GHOST_PID); // nonexistent key: an all-zero item, no revert
        keys[5] = PositionKey(3, 0); // an option nobody bought into
        PositionInfo[] memory items = lens.positionsByKeys(mid, BOB, keys);

        assertEq(items.length, keys.length, "aligned: length == number of input keys");
        for (uint256 j = 0; j < keys.length; ++j) {
            PositionInfo memory ref = markets.positionView(mid, BOB, keys[j].option, keys[j].pid);
            assertEq(uint256(items[j].option), uint256(keys[j].option), "option matches by index");
            assertEq(uint256(items[j].pid), uint256(keys[j].pid), "pid matches by index");
            assertEq(items[j].promoter, ref.promoter, "promoter same as Markets");
            assertEq(items[j].P, ref.P, "P same as Markets");
            assertEq(items[j].D, ref.D, "D same as Markets");
            assertEq(items[j].res, ref.res, "res same as Markets");
            assertEq(items[j].profitWeight, ref.profitWeight, "profitWeight same as Markets");
            assertFalse(ref.claimed, "Markets always returns claimed = false; Lens fills it in");
            assertTrue(
                items[j].claimed == settlement.positionClaimedOf(mid, BOB, keys[j].pid),
                "claimed filled in by Lens from Settlement"
            );
        }

        // Non-degeneracy precondition: this batch has both true and false
        assertTrue(items[0].claimed, "the b = 0 key shows as claimed");
        assertTrue(items[1].claimed, "pid1 shows as claimed");
        assertFalse(items[2].claimed, "pid2 shows as unclaimed");

        // On the pid == 0 key, both paths give the same answer
        assertTrue(
            items[0].claimed == ((settlement.claimedOf(mid, BOB) & 1) != 0),
            "pid == 0: positionClaimedOf == claimedOf & 1"
        );

        // A fully exited key is not skipped: P == 0, but the item is really in the array
        assertEq(items[3].P, 0, "emptied key P == 0");
        assertEq(uint256(items[3].pid), uint256(pid3), "emptied key still takes a slot, pid preserved");
        // The unknown-pid and empty-option items come back all zero, no revert
        assertEq(items[4].P, 0, "unknown pid: an all-zero item");
        assertEq(items[5].P, 0, "option nobody bought: an all-zero item");
        assertTrue(items[0].P > 0 && items[2].P > 0, "(precondition: two items really are nonzero)");
    }

    /// An empty array and an input of only nonexistent keys must both return empty items without reverting
    function test_lens_positionsByKeys_empty_and_unknown_never_revert() public view {
        PositionKey[] memory none = new PositionKey[](0);
        assertEq(lens.positionsByKeys(mid, BOB, none).length, 0, "empty array returns an empty array");
        PositionKey[] memory bad = new PositionKey[](2);
        bad[0] = PositionKey(255, GHOST_PID); // option index out of range
        bad[1] = PositionKey(0, GHOST_PID);
        PositionInfo[] memory items = lens.positionsByKeys(999_999, address(0xDEAD), bad);
        assertEq(items.length, 2, "a nonexistent market still returns two items");
        assertEq(items[0].P, 0, "all zero");
        assertFalse(items[0].claimed, "unclaimed");
    }

    // ===== Helpers =====

    function _hasBlock(PreviewBlock[] memory blks, uint8 reason) internal pure returns (bool) {
        for (uint256 i = 0; i < blks.length; ++i) {
            if (blks[i].reason == reason) return true;
        }
        return false;
    }

    /// The whole call reverts, and the full revert data (including arguments) is compared, not just whether
    /// it reverted
    function _assertReverts(address who, ClaimItem[] memory items, bytes memory want, string memory why) internal {
        vm.prank(who);
        (bool ok, bytes memory ret) = address(settlement)
            .call(
                abi.encodeWithSignature(
                    "claim((uint8,uint256,uint256,uint256)[],(bool,bool))", items, PayOut(false, false)
                )
            );
        assertFalse(ok, why);
        assertEq(keccak256(ret), keccak256(want), string.concat(why, ": revert data byte-identical"));
    }

    /// Asserts this item is rejected with `InvalidClaimItem(0)`; returns 1 so the caller can count
    function _assertInvalid(uint8 kind, uint256 a, uint256 b, string memory why) internal returns (uint256) {
        _assertReverts(BOB, _one(kind, a, b), abi.encodeWithSignature("InvalidClaimItem(uint256)", uint256(0)), why);
        return 1;
    }

    function _isInvalidItem(uint8 kind, uint256 a, uint256 b) internal returns (bool) {
        vm.prank(BOB);
        (bool ok, bytes memory ret) = address(settlement)
            .call(
                abi.encodeWithSignature(
                    "claim((uint8,uint256,uint256,uint256)[],(bool,bool))", _one(kind, a, b), PayOut(false, false)
                )
            );
        if (ok) return false;
        return bytes4(ret) == bytes4(keccak256("InvalidClaimItem(uint256)"));
    }

    function _one(uint8 kind, uint256 a, uint256 b) internal view returns (ClaimItem[] memory it) {
        it = new ClaimItem[](1);
        it[0] = ClaimItem(kind, mid, a, b);
    }
}
