// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {StakingInvariantsTest} from "../invariant/StakingInvariants.t.sol";
import {Vm} from "../base/Vm.sol";
import {PayOut} from "../../src/interfaces/UnrigTypes.sol";
import {Windows} from "../../src/lib/Windows.sol";

/// Targeted test: shrinking `cut.D` and then adding stake within the same second must not create credit from nothing.
///
/// No handler and no fuzzing: only the real entry points `stake` / `unstake` / `inject` / `advance` /
/// `classifyBallots` / `claimReward`, each sent by one of four plain addresses via `vm.prank`.
///
/// ===== Two interacting effects =====
/// (1) `A` is not a function of time alone. `StakingGlobal._accTo` always divides the stored `carry` by the current
///    `cut.D`, while `carry` is a remainder modulo the `d` in effect when it was written. Any write that lowers
///    `cut.D` (`unstake`, clipping in `_applyClips`, the 99x boost removal in `_stepEnd`) makes the next `_accTo`
///    advance `A` by `⌊carry / dNew⌋` within the same second, with not a single wei released. On its own this is
///    conserved (`ΔA·d == carry_old − carry_new`).
/// (2) The early return in `StakingPersonal._settle` requires exactly `aPaid == A(nowTs)`; otherwise it falls through
///    to a normal settlement. That segment has zero length, but the accumulator difference is real and must be
///    credited at the weight held when the jump happened.
///    An implementation that treats "already settled this second" as "`aPaid` already equals `A(nowTs)`" leaves the
///    just-settled account's `aPaid` before the jump; a `stake()` in the same second then raises the weight, and the
///    next settlement credits the whole jump at the new staked amount: `Δstake·k/P` wei credited from nothing.
///
/// ===== What this test catches =====
/// With the early return loosened, the whole system has only ever received 999 wei of injections, yet after this
/// sequence the books show 3,600,900; `claimReward` hits `RewardExceedsCredited` (selector `0xc9cab348`) and reverts
/// for good, so that account can never claim its rewards. None of the four assertions below may be loosened:
///   (a) after `stake`, `aPaid` must already be past the jump;
///   (b) after everyone is settled, the exact-equality reconciliation must not show more on the books than in cash;
///   (c) the first half of `S′`, `paid + owed ≤ injected`, must hold;
///   (d) this account's `claimReward` must actually pay out.
///
/// The jump in (1) is itself conserved, so this test asserts that `A` does jump.
///
/// ===== Second test: the five legs of the equality =====
/// In the scenario above only two legs of the equality are live (`owed` and `carry/P`).
/// `test_same_second_trick_with_all_five_legs_live`, further down, uses the same equality and the same real entry
/// points, makes the three otherwise always-zero legs (`poolOwed`, `sched − rel`, `orphan`) non-zero one by one, and
/// reruns the same four assertions in the new scenario.
contract SameSecondCutShrinkTest is StakingInvariantsTest {
    function _A1() internal view returns (uint256) {
        (uint256[2] memory A,,) = stk.xAccNow();
        return A[1];
    }

    /// Settles everyone through real entry points only: `advance` + `classifyBallots` (callable for any address)
    function _settleAll() internal {
        stk.advance(type(uint32).max);
        for (uint256 i = 0; i < V.length; ++i) {
            stk.classifyBallots(V[i], type(uint32).max);
        }
    }

    /// Settles everyone, then reconciles with the exact-equality form in `FundFlowInvariants.t.sol::_checkI8`.
    /// Returns `lhs − bal` (positive = more on the books than in cash).
    function _gap() internal returns (int256) {
        _settleAll();
        (, uint256[2] memory carryN, uint256[2] memory orphan) = stk.xAccNow();
        uint256 sched = stk.xSchedTotal(1);
        uint256 rel = stk.xRel(1);
        uint256 lhs = _owedSum(1) + _poolSum(1) + (sched - rel) + carryN[1] / P + orphan[1];
        return int256(lhs) - int256(_bal(1));
    }

    function test_same_second_cutD_shrink_then_stake_does_not_mint_credit() public {
        // -- (1) Bring total stake down to an easy number: only u0's 1000e18 remains --
        for (uint256 i = 1; i < V.length; ++i) {
            uint96 all = uint96(stk.stakeOf(V[i]));
            vm.prank(V[i]);
            stk.unstake(all, type(uint32).max);
        }
        uint96 rest = uint96(stk.stakeOf(V[0]) - 1000e18);
        vm.prank(V[0]);
        stk.unstake(rest, type(uint32).max);

        // -- (2) Inject 999 wei, wait until it is fully released, then anchor once --
        a1.mint(address(stk), 999);
        stk.inject(address(a1));
        vm.warp(block.timestamp + 40 days);
        stk.advance(type(uint32).max);
        vm.prank(V[0]);
        stk.stake(1, type(uint32).max);

        int256 g0 = _gap();
        assertEq(g0, int256(0), "precondition: books equal cash exactly after a clean settlement (zero slack)");

        // -- (3) Same second, same account: unstake to push cut.D below carry, then stake back --
        uint256 aBefore = _A1();
        vm.prank(V[0]);
        stk.unstake(900e18, type(uint32).max); // cut.D: 1000e18+1 → 100e18+1, while carry = 999e18
        uint256 aAfter = _A1();
        (, uint256 aPaidAfterUnstake) = stk.xAPaid(V[0]);
        (, uint40 lastAt) = stk.xAcct1(V[0]);

        log("cutD after unstake", uint256(stk.xCutD()));
        log("carry after unstake", stk.assetRaw(1).carry);
        log("k = A_after - A_before", aAfter - aBefore);

        // Non-degeneracy preconditions: the jump must really happen, otherwise the assertions below are vacuous
        assertEq(uint256(lastAt), block.timestamp, "precondition: u0 is already marked settled for this second");
        assertTrue(aAfter > aBefore, "precondition: A did jump within the same second (cut.D shrank)");
        assertTrue(aPaidAfterUnstake < aAfter, "precondition: aPaid is behind A(nowTs)");

        uint256 k = aAfter - aBefore;
        uint96 x = 400_000e18;
        vm.prank(V[0]);
        stk.stake(x, type(uint32).max);

        // (a) The early return requires exactly `aPaid == A(nowTs)`, so this call must really settle again
        (, uint256 aPaidAfterStake) = stk.xAPaid(V[0]);
        log("u0 aPaid after stake", aPaidAfterStake);
        assertEq(
            aPaidAfterStake,
            aAfter,
            "stake must move aPaid past the jump (the defect leaves it before the jump and over-credits x*k/P)"
        );

        // -- (4) Advance one second, settle everyone, reconcile --
        vm.warp(block.timestamp + 1);
        int256 g1 = _gap();
        log("gap after the trick", uint256(g1 >= 0 ? uint256(g1) : uint256(-g1)));
        log("buggy build would over-credit x*k/P", (uint256(x) * k) / P);

        // (b) Books must not exceed cash. The only tolerance is one ⌊·/P⌋ floor per account, in the direction of
        // books below cash.
        assertTrue(g1 <= int256(0), "books must not exceed cash (with the defect this is +x*k/P)");
        assertTrue(g1 >= -int256(V.length + 1), "books must not fall below cash beyond one rounding floor per account");

        // (c) First half of S′
        (uint128 injected, uint128 paidOut) = stk.xFlow(1);
        uint256 debts = _owedSum(1) + _poolSum(1);
        log("injected", uint256(injected));
        log("debts", debts);
        assertLe(uint256(paidOut) + debts, uint256(injected), "S' paid+owed <= injected");

        // (d) This account must really be able to claim (otherwise it hits RewardExceedsCredited 0xc9cab348 and
        // reverts for good)
        vm.prank(V[0]);
        (bool ok,) = address(stk)
            .call(abi.encodeWithSignature("claimReward((bool,bool),uint32)", PayOut(false, false), type(uint32).max));
        assertTrue(ok, "claimReward must pay out (with the defect it reverts with RewardExceedsCredited for good)");
    }

    // ══════════════════════════════════════════════════════════════════════
    // The five legs of the exact-equality reconciliation: making the three always-zero legs non-zero
    // ══════════════════════════════════════════════════════════════════════
    //
    // In the test above, the equality in `_gap()`
    //   `Σ⌊owed/P⌋ + Σ⌊poolOwed/P⌋ + (sched − rel) + ⌊carry/P⌋ + orphan == balance`
    // has only two live legs (`owed` and `carry/P`): nobody voted, so `poolOwed` is always 0; the injection was
    // fully released, so `sched − rel` is always 0; total stake never reached 0, so `orphan` is always 0.
    // A field that always holds its default value compares as `0 == 0` however often it is checked.
    //
    // The test below uses the same equality and the same real entry points, but widens the scenario so that all five
    // legs really take part in the comparison. The three dead legs come alive as follows (each through the code
    // paths the contract actually takes, not by writing state directly):
    //
    // (1) `poolOwed` (`m.pl` in `StakingPersonal._slow`) only arises on the slow path, which is taken when
    //    `Hmax + Lmax > sEff`. `_lockedUpper` (the unstake floor) keeps `Σ coef = Σ(c − X − W)`, i.e. none of the
    //    winning part `W`. So: cast two ballots on the same key, reveal one (wins, `W = c₁`, `coef = 0`) and leave
    //    the other unrevealed (loses, `coef = c₂`); after classification the floor is just `c₂`. Unstake down to the
    //    floor: `Hmax = min(W, S)`, `Lmax = c₂`, their sum exceeds `S`, so on the slow path
    //    `cap = S − Lc < W` → `pp > 0` → the 99x boost share is split off into the pool.
    //    `_windowsOver` in `_tailFlush` keeps it there: as long as the account still holds a key whose window has not
    //    finished, `_flushPool` does not turn the pool into a re-injection. So a second key `gB`, whose window has
    //    not started yet, is kept open.
    //
    // (2) `sched − rel`: injections release linearly over 30 days. The second injection lands mid-window, so only
    //    part of it is released by the reconciliation point; and at the key's window end `_stepEnd` turns the
    //    losing-vote amount into a re-injection added to `sched`, none of which is released yet. Together these make
    //    this term a few thousand wei at the reconciliation point, not 0.
    //
    // (3) `orphan` (the `d == 0` branch of `StakingGlobal._accTo`) needs "total stake is 0 for some period while
    //    release continues". So at the end both keys' windows are run out, everyone unstakes to zero
    //    (`cut.D == 0`), and one more injection is made and its start boundary crossed: release continues with no
    //    owner.
    //    This term is mutually exclusive with (1) by construction: `poolOwed` needs the account to hold a key whose
    //    window is still open ⇒ it has stake ⇒ `cut.D > 0` ⇒ the orphan term is 0. So it is checked on its own at
    //    the final reconciliation point, not at the same moment as the other four; the equality is exact at every
    //    reconciliation point.
    //
    // This test also reruns the four assertions above unchanged (only the scenario and the numbers differ), so it is
    // both the non-degeneracy proof for the five legs and a second targeted test of the same sequence.

    bytes32 constant SALT9 = keccak256("x9min-legs");
    address constant CREATOR9 = address(0xC0);
    uint32 constant MAXC = type(uint32).max;

    /// `IStaking.RewardRecycled(address,uint32,uint256,uint8,address)`
    /// (`kind`: 0 = re-injection at a key's window end, 1 = released while nothing was staked,
    /// 2 = clipped-boost dividends written back)
    bytes32 constant RECYCLED_SIG = keccak256("RewardRecycled(address,uint32,uint256,uint8,address)");

    /// Money this test injected itself (accumulated by `_inject9`). The test's own number; reads none of the
    /// contract's books.
    uint256 internal injFromTest;
    /// Running total of asset-1 amounts in the re-injection event stream, and the part with `kind == 0`
    /// (re-injection at a key's window end)
    uint256 internal recEvt;
    uint256 internal recEvtEnd;

    /// `gA`: the key with one winning and one losing ballot; `gB`: a key that only pins "this account still has a
    /// window that has not finished"
    uint32 internal gA;
    uint32 internal gB;

    struct Legs {
        uint256 owed;
        uint256 pool;
        uint256 unrel;
        uint256 carryP;
        uint256 orphan;
        uint256 sched;
        uint256 rel;
        uint256 bal;
        int256 gap;
    }

    function _bnd9(uint256 k) internal view returns (uint256) {
        return Windows.bnd(k, stk.xU0());
    }

    function _per9(uint256 t) internal view returns (uint256) {
        return Windows.per(t, stk.xU0());
    }

    function _hash9(uint256 mid, address v, uint8 opt) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), mid, v, opt, SALT9));
    }

    /// Opens a market whose commit window (`[E+120h, E+144h)`) is open right now, and has `u` commit `amt`.
    /// Same stub parameters as `StakingHandler.hOpenAndCommit`, except that the caller chooses `E` so the key index
    /// comes out exactly.
    function _commit9(uint256 mid, uint40 E, address u, uint8 opt, uint96 amt) internal {
        markets.setBrief(mid, CREATOR9, E, 3, uint40(uint256(E) - 79 hours));
        vm.prank(u);
        voting.commit(mid, _hash9(mid, u, opt), amt, 0);
    }

    /// Injects and keeps the test's own record: `injFromTest` is how much this test actually sent to the contract,
    /// independent of how the contract books it. The expected value for the `sched` side of the equality relies on
    /// it, not on `flow.injected`.
    function _inject9(uint256 amt) internal {
        a1.mint(address(stk), amt);
        stk.inject(address(a1));
        injFromTest += amt;
    }

    /// Adds the asset-1 `RewardRecycled` events emitted since `vm.recordLogs()` into `recEvt` / `recEvtEnd`.
    /// `getRecordedLogs` clears the buffer on every read, so this can only accumulate; call it at every
    /// reconciliation point.
    function _drainRec() internal {
        Vm.Log[] memory ls = vm.getRecordedLogs();
        for (uint256 i = 0; i < ls.length; ++i) {
            if (ls[i].emitter != address(stk)) continue;
            if (ls[i].topics.length < 2 || ls[i].topics[0] != RECYCLED_SIG) continue;
            if (address(uint160(uint256(ls[i].topics[1]))) != address(a1)) continue;
            (, uint256 amount, uint8 kind,) = abi.decode(ls[i].data, (uint32, uint256, uint8, address));
            recEvt += amount;
            if (kind == 0) recEvtEnd += amount;
        }
    }

    /// Window-end re-injection rule: the key whose window ends at `k = g+1+M` turns its losing-vote amount into a
    /// re-injection of `⌊lossR·ΔA/P⌋`, with `ΔA` taken between the accumulators at the two ends of that key's window
    /// (`aAt[g+1+M] − aAt[g+1]`); the remainder goes into `carry`.
    /// Both inputs come from the harness interface (`lossR` from `xKeyC`, the two ends from `xAAt`); not a single byte
    /// of the release table is read.
    /// A key whose window end has not been processed yet counts as 0 (never started, `started == 0`, or `pDone` has
    /// not reached `g+1+M`).
    function _r3End9(uint32 g) internal view returns (uint256) {
        (, uint96 lossR, uint8 started) = stk.xKeyC(g);
        if (started == 0 || uint256(stk.xPDone()) < uint256(g) + 1 + M) return 0;
        (, uint256 aS) = stk.xAAt(uint32(uint256(g) + 1));
        (, uint256 aE) = stk.xAAt(uint32(uint256(g) + 1 + M));
        // The rule also caps the result at `Rel(bnd(k))` (`if (r > o.R[a]) r = o.R[a];` in `StakingGlobal._stepEnd`).
        // The cap is deliberately left out here, for two reasons:
        //   (1) `Rel(bnd(k))` is a per-boundary value inside the `_step` loop and cannot be read afterwards (the
        //       harness only has the current `xRel`);
        //   (2) more importantly, the assertion compares the uncapped formula with what actually happened in the
        //       `RewardRecycled` events. If the cap ever fired, the events would be smaller than the formula and the
        //       assertion would fail. So this is a stricter check, not a missing term: in normal operation the cap
        //       does not fire, and this scenario is normal operation. If the assertion ever fails, the scenario has
        //       left normal operation, and the scenario is what needs checking, not the assertion.
        return (uint256(lossR) * (aE - aS)) / P;
    }

    /// Settles everyone, then reads the five terms of the equality one by one (reading exactly what `_gap()` reads),
    /// and also pins the `sched` side on its own.
    ///
    /// Why pin it separately: `sched` and `rel` only enter the equality as a difference; adding 12345 to both leaves
    /// the difference unchanged, so the equality alone would pass either way.
    ///
    /// Where the expected values come from (they must not come from the implementation); none of the three reads the
    /// release table:
    ///   (1) the injected half: `injFromTest`, the money this test sent in via `_inject9` (the test's own number);
    ///   (2) the re-injected half: the running total of the `RewardRecycled` event stream (`IStaking`). The events
    ///      are the external record of re-injections, a separate path from the prefix sum `s0` of the `rec[]`
    ///      table, so this is not the tautology of reading the table tail back and comparing it with itself;
    ///   (3) the window-end part of that total is computed again independently as `⌊lossR·ΔA/P⌋` (`_r3End9`),
    ///      which checks exactly what leg (2) above claims: "`_stepEnd` turns the losing-vote amount into a
    ///      re-injection".
    function _legs9(string memory tag) internal returns (Legs memory L) {
        _settleAll();
        (, uint256[2] memory carryN, uint256[2] memory orphan) = stk.xAccNow();
        L.sched = stk.xSchedTotal(1);
        L.rel = stk.xRel(1);
        L.owed = _owedSum(1);
        L.pool = _poolSum(1);
        L.unrel = L.sched - L.rel;
        L.carryP = carryN[1] / P;
        L.orphan = orphan[1];
        L.bal = _bal(1);
        L.gap = int256(L.owed + L.pool + L.unrel + L.carryP + L.orphan) - int256(L.bal);

        log(tag);
        log("  owed", L.owed);
        log("  pool", L.pool);
        log("  sched-rel", L.unrel);
        log("  carry/P", L.carryP);
        log("  orphan", L.orphan);
        log("  bal", L.bal);

        // -- The `sched` side: neither expected value reads the release table --
        _drainRec();
        log("  recEvt", recEvt);
        (uint128 injected,) = stk.xFlow(1);
        assertEq(uint256(injected), injFromTest, "injected == money this test sent in");
        assertEq(
            L.sched,
            injFromTest + recEvt,
            "total scheduled == injected by this test + re-injection events (pins the sched side on its own)"
        );
        assertEq(
            recEvtEnd,
            _r3End9(gA) + _r3End9(gB),
            unicode"window-end re-injection == ⌊lossR·ΔA/P⌋ (ΔA between the two ends of the key window)"
        );
        // Also pins the re-injection table to the event stream: the prefix sum at the table tail is the total
        // re-injected so far. This is a separate path from the assertion above (the table tail goes through
        // `entryRaw`, the expected value through the events), so changing only the `rec` branch of `entryRaw`
        // also fails here.
        assertEq(
            uint256(stk.entryRaw(1, true, stk.assetRaw(1).nRec).s0),
            recEvt,
            "prefix sum at re-injection table tail == re-injection events total"
        );

        // The direction half is strict: books must not exceed cash.
        assertTrue(L.gap <= int256(0), "equality: books must not exceed cash");
        // The other direction only allows rounding floors: one ⌊·/P⌋ each for every account's owed and poolOwed, plus
        // one each for carry and orphan.
        assertTrue(
            L.gap >= -int256(V.length + 1),
            "equality: books must not fall below cash beyond one rounding floor per account"
        );
    }

    // ----- The four stages of the scenario -----

    /// Clears the field, casts two ballots on one key (one wins, one loses), and after classification unstakes u1
    /// down to the unstake floor
    function _leg_stage1() internal {
        for (uint256 i = 2; i < V.length; ++i) {
            uint96 all = uint96(stk.stakeOf(V[i]));
            vm.prank(V[i]);
            stk.unstake(all, MAXC);
        }
        uint96 r1 = uint96(stk.stakeOf(V[1]) - 10e18);
        vm.prank(V[1]);
        stk.unstake(r1, MAXC);
        uint96 r0 = uint96(stk.stakeOf(V[0]) - 99e18);
        vm.prank(V[0]);
        stk.unstake(r0, MAXC);

        // The allowance uses the balance at `nowTs − 72h` (WP Ch.5, "Voting Eligibility and Allowance";
        // `(hist − used)/10`), so wait 72 hours until the look-back balance reflects the stake set above
        vm.warp(block.timestamp + 73 hours);

        uint40 E = uint40(block.timestamp - 121 hours);
        _commit9(101, E, V[1], 1, 1e18); // revealed → wins
        _commit9(102, E, V[1], 2, 9e17); // not revealed → loses (`_voteState` checks unrevealed first)
        gA = uint32(_per9(uint256(E) + 168 hours));

        vm.warp(block.timestamp + 24 hours); // reveal window [E+144h, E+168h)
        vm.prank(V[1]);
        voting.reveal(101, 1, SALT9);

        vm.warp(uint256(E) + 168 hours + 1); // classification is only possible after R
        stk.classifyBallots(V[1], MAXC);

        // `_lockedUpper` keeps `Σ(c − X − W)`: none of the 1e18 that won, only the 9e17 that lost
        uint256 lk = stk.xLockedUpper(V[1], uint40(block.timestamp));
        assertEq(lk, 9e17, "precondition: the unstake floor is only the losing ballot (the winning W takes no floor)");
        uint96 d1 = uint96(stk.stakeOf(V[1]) - lk);
        vm.prank(V[1]);
        stk.unstake(d1, MAXC);
        log("u1 stake at floor", stk.stakeOf(V[1]));
    }

    /// Two injections and crossing the key start: the first is fully released by the reconciliation point, the
    /// second is still releasing
    function _leg_stage2() internal {
        _inject9(4000);

        vm.warp(_bnd9(uint256(gA) + 1) + 1 hours);
        stk.advance(MAXC); // `_stepStart`: the 99x boost enters cut.D
        log("cutD in window", uint256(stk.xCutD()));

        vm.warp(_bnd9(uint256(gA) + 20));
        stk.advance(MAXC);
        _inject9(6000); // only part of this one is released by the reconciliation point
    }

    /// Opens a second key gB (window not yet started), then unstakes u1 back to the floor: the preconditions for the
    /// slow path and for the pool not being flushed
    function _leg_stage3() internal {
        // Stake a little more first, so that the look-back balance 72 hours later covers the allowance for the gB
        // ballot
        vm.warp(_bnd9(uint256(gA) + 1 + M) - 121 hours);
        stk.advance(MAXC);
        vm.prank(V[1]);
        stk.stake(10e18, MAXC);

        // The second market's reveal end R2 lands exactly on gA's window end → gB = gA + M + 1, whose window starts
        // after the reconciliation point
        vm.warp(_bnd9(uint256(gA) + 1 + M) - 47 hours);
        stk.advance(MAXC);
        uint40 E2 = uint40(block.timestamp - 121 hours);
        _commit9(201, E2, V[1], 1, 5e17); // also left unrevealed; this ballot only keeps a window open
        gB = uint32(_per9(uint256(E2) + 168 hours));
        assertEq(uint256(gB), uint256(gA) + 1 + M, "precondition: gB's window starts after the reconciliation point");

        uint256 lk2 = stk.xLockedUpper(V[1], uint40(block.timestamp));
        uint96 d2 = uint96(stk.stakeOf(V[1]) - lk2);
        vm.prank(V[1]);
        stk.unstake(d2, MAXC); // back to the floor: `Hmax + Lmax > sEff` → the next settlement takes the slow path
        log("u1 stake at floor 2", stk.stakeOf(V[1]));
    }

    function _A1now() internal view returns (uint256) {
        (uint256[2] memory A,,) = stk.xAccNow();
        return A[1];
    }

    function test_same_second_trick_with_all_five_legs_live() public {
        // Re-injection events are recorded from here on: `_legs9` drains them with `_drainRec()` at every
        // reconciliation point. None can be missed before this point: the first money in this test is only injected
        // in `_leg_stage2`, so any re-injection before that is 0 wei, and `_appendRec` returns on 0 without emitting.
        vm.recordLogs();
        _leg_stage1();
        _leg_stage2();
        _leg_stage3();

        // -- Cross gA's window end: `_stepEnd` removes the boost and turns the losing-vote amount into a
        // re-injection --
        vm.warp(_bnd9(uint256(gA) + 1 + M) + 1 hours);
        stk.advance(MAXC);

        // -- Reconciliation point 1: the first four legs all take part --
        Legs memory L0 = _legs9("legs at MAIN");
        assertTrue(L0.owed > 0, "precondition: owed leg non-zero");
        assertTrue(L0.pool > 0, "precondition: poolOwed leg non-zero (slow path split the boost into the pool)");
        assertTrue(L0.unrel > 0, "precondition: unreleased leg non-zero");
        assertTrue(L0.carryP > 0, "precondition: carry/P leg non-zero");
        assertEq(L0.orphan, 0, "precondition: total stake is not 0 here, so the orphan term must be 0");
        assertFalse(
            stk.xWindowsOver(V[1], uint40(block.timestamp)),
            "precondition: u1 still has an open window, so _flushPool does not flush the pool"
        );

        _leg_trick();
    }

    /// The sequence from the first test: within one second, push `cut.D` below `carry`, then add stake
    function _leg_trick() internal {
        stk.advance(MAXC);
        vm.prank(V[0]);
        stk.stake(1, MAXC); // anchor once: sets carry to a known value

        Legs memory L1 = _legs9("legs after anchor");
        assertTrue(
            L1.pool > 0 && L1.unrel > 0 && L1.carryP > 0 && L1.owed > 0, "precondition: 4 legs non-zero after anchor"
        );

        uint256 carryNow = stk.assetRaw(1).carry;
        uint256 dNow = uint256(stk.xCutD());
        uint256 floorD = dNow - stk.stakeOf(V[0]) + 1; // u0 keeps at least 1 wei, so cut.D cannot go below this
        assertTrue(carryNow > 20 * P, "precondition: carry is large enough to produce a real jump");
        // Target `cut.D` is `(carry − 2P)/9`: a jump of 9 that still leaves 2 wei of remainder, so the `carry/P` leg
        // is still non-zero after the jump (an exact division would clear it to 0 and the test would degenerate again)
        uint256 want = (carryNow - 2 * P) / 9;
        assertTrue(want >= floorD, "precondition: target cut.D is reachable");

        uint256 aBefore = _A1now();
        uint96 U = uint96(dNow - want);
        vm.prank(V[0]);
        stk.unstake(U, MAXC);
        uint256 aAfter = _A1now();
        (, uint256 aPaidAfterUnstake) = stk.xAPaid(V[0]);
        (, uint40 lastAt) = stk.xAcct1(V[0]);

        log("cutD after unstake", uint256(stk.xCutD()));
        log("carry after unstake", stk.assetRaw(1).carry);
        log("k = A_after - A_before", aAfter - aBefore);

        assertEq(uint256(lastAt), block.timestamp, "precondition: u0 is already marked settled for this second");
        assertTrue(aAfter > aBefore, "precondition: A did jump within the same second (cut.D shrank)");
        assertTrue(aPaidAfterUnstake < aAfter, "precondition: aPaid is behind A(nowTs)");

        uint256 k = aAfter - aBefore;
        uint96 x = 400_000e18;
        vm.prank(V[0]);
        stk.stake(x, MAXC);

        // (a) The early return requires exactly `aPaid == A(nowTs)`, so this call must really settle again
        (, uint256 aPaidAfterStake) = stk.xAPaid(V[0]);
        log("u0 aPaid after stake", aPaidAfterStake);
        assertEq(
            aPaidAfterStake,
            aAfter,
            "stake must move aPaid past the jump (the defect leaves it before the jump and over-credits x*k/P)"
        );

        // -- Reconciliation point 2: (b), the equality, is asserted inside `_legs9` --
        vm.warp(block.timestamp + 1);
        log("buggy build would over-credit x*k/P", (uint256(x) * k) / P);
        Legs memory L2 = _legs9("legs after the trick");
        assertTrue(L2.owed > 0, "precondition: owed leg non-zero");
        assertTrue(L2.pool > 0, "precondition: poolOwed leg non-zero");
        assertTrue(L2.unrel > 0, "precondition: unreleased leg non-zero");
        assertTrue(L2.carryP > 0, "precondition: carry/P leg non-zero");

        // (c) First half of S′.
        //
        // `paidOut` is exactly zero at this point, and it must be asserted as exactly zero for the check to compare
        // anything: `flow[i].paidOut` is incremented in only one place, `StakingGlobal._payRewardG`, which only
        // `claimReward` reaches; `inject` only reads it to compute `held`, and `stake` / `unstake` / `advance` /
        // `classifyBallots` never touch it. This scenario has not called `claimReward` up to this line, so it must
        // be 0. With only a `≤` covering an always-zero term, replacing `paidOut` in `xFlow` with the constant 0
        // would still pass. Pinned to exactly zero, a `paidOut` misread by a single wei fails on this line.
        {
            (uint128 injected, uint128 paidOut) = stk.xFlow(1);
            uint256 debts = _owedSum(1) + _poolSum(1);
            log("injected", uint256(injected));
            log("debts", debts);
            assertTrue(uint256(injected) > 0, "precondition: something was injected, else both sides are 0");
            assertEq(uint256(paidOut), 0, "precondition: nothing paid out yet (the slack in S' must be exactly zero)");
            // Non-degeneracy precondition: the injected amount must be below the over-credit `x·k/P`, otherwise (c)
            // cannot tell the two apart.
            assertTrue(
                uint256(injected) < (uint256(x) * k) / P,
                "precondition: injected < the x*k/P over-credited by the defect, so (c) catches the defect"
            );
            assertLe(uint256(paidOut) + debts, uint256(injected), "S' paid+owed <= injected");
        }

        // (d) This account must really be able to claim (otherwise it hits RewardExceedsCredited 0xc9cab348 and
        // reverts for good)
        uint256 balBefore = a1.balanceOf(V[0]);
        vm.prank(V[0]);
        (bool ok,) =
            address(stk).call(abi.encodeWithSignature("claimReward((bool,bool),uint32)", PayOut(false, false), MAXC));
        assertTrue(ok, "claimReward must pay out (with the defect it reverts with RewardExceedsCredited for good)");

        // After the claim, `paidOut` moves from "exactly zero" to "equal to the actual transfer, to the wei": from
        // here on the value has content, and it is still not left to the loose inequality in (c) (the slack there is
        // over 5000 wei, and any misrecording smaller than that would slip through).
        {
            uint256 claimed = a1.balanceOf(V[0]) - balBefore;
            log("u0 claimed (asset1)", claimed);
            assertTrue(claimed > 0, "precondition: u0 really received money, so (d) is not testing NothingToClaim");
            (, uint128 paidOut2) = stk.xFlow(1);
            assertEq(uint256(paidOut2), claimed, "paid-out counter must equal the actual transfers to the wei");
        }

        _leg_orphan();
    }

    /// Wrap-up: both keys' windows run out → everyone unstakes to zero → `cut.D == 0` → one more injection, released
    /// with no owner
    function _leg_orphan() internal {
        vm.warp(_bnd9(uint256(gB) + 1 + M) + 1 hours);
        stk.advance(MAXC);
        _settleAll();
        for (uint256 i = 0; i < V.length; ++i) {
            uint256 st = stk.stakeOf(V[i]);
            if (st == 0) continue;
            uint256 lk = stk.xLockedUpper(V[i], uint40(block.timestamp));
            assertEq(lk, 0, "precondition: all windows have run out, so the unstake floor is zero");
            vm.prank(V[i]);
            stk.unstake(uint96(st), MAXC);
        }
        assertEq(uint256(stk.xCutD()), 0, "precondition: total stake is zero (the switch for the orphan branch)");

        _inject9(9000);
        vm.warp(_bnd9(_per9(block.timestamp) + 2) + 5 hours); // cross its start boundary so release starts

        Legs memory L3 = _legs9("legs at tail (orphan)");
        assertTrue(L3.orphan > 0, "precondition: orphan leg non-zero (total stake is 0 while release continues)");
        assertTrue(L3.unrel > 0, "precondition: unreleased leg non-zero");
        assertTrue(L3.owed > 0, "precondition: owed leg non-zero");
    }
}
