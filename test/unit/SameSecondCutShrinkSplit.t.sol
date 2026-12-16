// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, MarketsStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {Outcome} from "../../src/Outcome.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakeVote} from "../../src/split/StakeVote.sol";
import {StakeLedgerSplitHarness, StakeFundSplitHarness} from "../base/StakeSplitHarness.sol";
import {PayOut} from "../../src/interfaces/UnrigTypes.sol";
import {Windows} from "../../src/lib/Windows.sol";

/// Targeted test on the split layout: the deterministic scenario from `SameSecondCutShrink.t.sol`, ported unchanged
/// to the three-contract `StakeLedger` + `StakeFund` + `StakeVote` layout. Wiring copied from
/// `StakingLayoutEquivalence.t.sol::_deployThree`.
///
/// ===== Why the port is needed =====
/// The scenario hinges on the early return in `StakingPersonal._settle`, and `src/split/StakeFund.sol` is
/// `is StakingPersonal`, so both layouts share that code. But shared code is not tested code:
///   · `SameSecondCutShrink.t.sol` exercises `StakingOracleHarness` (the single-contract layout);
///   · `StakingLayoutEquivalence.t.sol` is a differential test (the two layouts agree to the wei). Both sides share the
///     same engine source, so if both are wrong together it still passes: a differential test cannot prove fund
///     conservation.
///
/// ===== How the split layout differs from the single-contract layout (exactly what needs checking) =====
///   · The money (both dividend assets) sits in `StakeLedger`: `inject` receives it there and `payReward` pays from
///     there, so the "balance" on the right-hand side of the reconciliation is the global ledger's balance, not the
///     fund ledger's;
///   · `A` / `carry` / `cut.D` / the release table live in `StakeLedger`, while `aPaid` / `owed` / `poolOwed` /
///     `acct1` live in `StakeFund`. The inconsistency in this scenario arises exactly between these two halves, so in
///     the split layout it is a cross-contract inconsistency;
///   · the `_b*` hooks are cross-contract calls (`_b1Sync` → `ledger.sync()`, `_b4WriteCut` → `ledger.writeCut()`,
///     `_b7PayReward` → `ledger.payReward()`), not internal functions;
///   · the three gate hooks moved to `StakeVote`; `advance` is forwarded from the fund ledger to the global ledger;
///   · `StakeFund.stakeOf` always does `revert MovedToLens()`, so stake can only be read from the raw slots.
///
/// ===== Five assertions (the first four map one-to-one to `SameSecondCutShrink.t.sol`; one test each here) =====
///   (a) after `stake`, `aPaid` must already be past the jump;
///   (b) after everyone is settled, the exact-equality reconciliation of `FundFlowInvariants.t.sol::_checkI8` must not
///       show more on the books than in cash;
///   (c) the first half of `S′`, `paid + owed ≤ injected`, must hold;
///   (d) this account's `claimReward` must actually pay out;
///   (e) release during the stretch with zero total stake (the orphan) also enters the same equality, and the books
///       still must not exceed cash.
///
/// Why one test per assertion: with all four in one test, once (a) reverts, (b)(c)(d) never run.
/// One test each, sharing the same scenario, makes each an independent check.
///
/// Non-degeneracy preconditions are all written as assertions, inside the shared scenario function, so each test
/// carries its own copy: the jump must really happen, `carry ≥ cut.D after shrinking` must hold, the jump must be
/// exactly `⌊carry/dNew⌋`, and the amount that would be over-credited must be far larger than the rounding
/// tolerance; otherwise the assertions that follow are vacuous.
///
/// ══════════════════════════════════════════════════════════════════════════
/// ===== Making all five legs of the equality live =====
///
/// The equality
///
///     `Σ⌊owed/P⌋ + Σ⌊poolOwed/P⌋ + (sched − rel) + ⌊carry/P⌋ + orphan == balance`
///
/// has only 2 live legs if only `_scenario()` runs (`owed` and `carry`); the other three are always 0, and a field
/// that always holds its default value compares as `0 == 0` however often it is checked. So the scenario is extended
/// until the other three are non-zero at a reconciliation point too:
///
///   · `poolOwed` (pending pool debt): `_slow` does `m.pl += 99·pp·ΔA`, and for
///     `pp = min(W,S) − min(W, S − Lc)` to be non-zero, the same sub-segment must contain both a correctly voted key
///     (`W > 0`) and a zero-dividend key (`coef = c − X − W > 0`); with `Lc = 0`, `cap = S` and `pp` is always 0.
///     So u0 votes once in each of two periods: the earlier ballot is committed but never revealed (`_voteState`
///     treats unrevealed as LOSS, `coef = 5,000e18`), the later one votes correctly (`W = 30,000e18`); stake is then
///     brought down to `S = 5,000e18`, giving `cap = S − Lc = 0` and `pp = min(W,S) = 5,000e18`.
///     The other half matters just as much: the window must not run out. As soon as `_windowsOver` holds,
///     `_tailFlush` calls `_flushPool`, and `_applyCut` also flushes the integer part through `_poolAmt`; poolOwed
///     immediately drops back to `< P` and `_poolSum` goes to zero. So the reconciliation point sits in the stretch
///     where the earlier key's window has ended and the later key's is still open.
///   · `sched − rel`: at the earlier key's window end, `_stepEnd` writes `lossR·ΔA/P` as a re-injection (the
///     zero-dividend share). It has only just been scheduled and none of it is released, so the "unreleased" term is
///     non-zero right there.
///   · `orphan`: `_accTo` only produces an orphan in its `cut.D == 0` branch. Creating one needs total stake at 0
///     while release continues; see (e).
///
/// Why `orphan` and `poolOwed` cannot both be non-zero at the same reconciliation point:
///   `orphan ≠ 0` ⟹ `cut.D == 0` ⟹ every account's `stake` is 0 and every key's `99·(addW − clipped)` is 0;
///   but `poolOwed ≥ P` needs `pp > 0` for some account, and `pp ≤ min(W, S)` needs `S = sEff > 0`.
///   The only way to bring that account's `stake` to zero is `unstake` (through `_applyCut → _poolAmt`, which flushes
///   poolOwed on the spot); there are also only two ways to clear `99·(addW − clipped)`: `_stepEnd` (the window ran
///   out ⟹ the next `_settleFlush` flushes poolOwed) or clipping in `_rebaseOps` (needs `_applyCut` ⟹ flushed as
///   well). All of these paths are mutually exclusive.
///   So there are two reconciliation points: the (b)(c)(d) point checks the `owed / poolOwed / (sched−rel) / carry`
///   legs, the (e) point checks `owed / (sched−rel) / carry / orphan`; each of the five legs is compared.
///
/// The two halves of `sched − rel` are pinned separately: the equality only contains the difference, so adding the
/// same constant to both leaves it unchanged, and any form of the equality would pass either way. To give this leg
/// an independent check, each half is anchored to another source: `sched` to
/// `flow.injected + re-injection table tail` (checked at both reconciliation points), and `rel`, at the (b) point,
/// to `flow.injected` (by then both injections are fully released, so what remains unreleased in the table is the
/// re-injection just written). Both are written as precondition assertions.
/// Dropping the "unreleased" term from the equality itself must also fail; that shows the term really enters the
/// equality and is not only checked by a precondition.
contract SameSecondCutShrinkSplitTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;

    // Three-contract layout
    StakeLedgerSplitHarness ledger;
    StakeFundSplitHarness fund;
    StakeVote vote;
    Outcome o;
    SovereignVoting voting;

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 constant P = 1e18;
    uint256 U0;

    /// The large stake added in that second (the amount that would be over-credited is `x·k/P`)
    uint96 constant X_STAKE = 400_000e18;

    address constant CREATOR = address(0xC0);
    bytes32 constant SALT = keccak256("x9split");

    /// Earlier key (committed, not revealed → LOSS): this amount is the `coef`, i.e. the `Lc` in `_segSplit`
    uint96 constant LOSS_AMT = 5_000e18;
    /// Later key (voted correctly): this amount is `W`
    uint96 constant WIN_AMT = 30_000e18;
    /// Second injection. Kept small on purpose: the over-credit is 3,600,000, and for (c) to tell the two apart,
    /// "unreleased + carry/P" must not swamp those 3,600,000.
    uint256 constant INJ2 = 2_000_000;

    uint32 GB; // earlier key (LOSS)
    uint32 GA; // later key (WIN)

    address[4] V = [address(0xA901), address(0xA902), address(0xA903), address(0xA904)];

    // ══════════════ Wiring (as in StakingLayoutEquivalence.t.sol::_deployThree) ══════════════

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        markets = new MarketsStub();
        unrig = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0 = new ERC20Mock("DAI", "DAI", 18);
        a1 = new ERC20Mock("WETH", "WETH", 18);

        uint64 n = vm.getNonce(address(this));
        address pFund = _addr(address(this), n + 1);
        address pVote = _addr(address(this), n + 2);
        address pVoting = _addr(address(this), n + 4);

        // `VOTING_` in all three contracts is the real SovereignVoting; only the fund ledger's "who may call escrow"
        // points at the vote ledger
        StakingCfg memory cl = _cfg(pVoting, address(0), pFund);
        ledger = new StakeLedgerSplitHarness(cl);

        StakingCfg memory cf = _cfg(pVoting, address(ledger), pFund);
        fund = new StakeFundSplitHarness(cf, pVote);
        assertEq(address(fund), pFund, "fund addr");

        vote = new StakeVote(pVoting, address(fund), address(unrig), U0, 0);
        assertEq(address(vote), pVote, "vote addr");

        o = new Outcome(address(markets), address(admin), pVoting);
        voting = new SovereignVoting(address(vote), address(o), U0);
        assertEq(address(voting), pVoting, "voting addr");

        // Same numbers as `StakingInvariants.t.sol::setUp`: 300k / 600k / 900k / 1.2M, 3,000,000e18 in total
        for (uint256 i = 0; i < V.length; ++i) {
            unrig.transfer(V[i], 4_000_000e18);
            vm.startPrank(V[i]);
            unrig.approve(address(fund), type(uint256).max); // the staked token is held by the fund ledger
            fund.stake(uint96(300_000e18 * (i + 1)), 0);
            vm.stopPrank();
        }

        vm.warp(T0 + 100 hours);
    }

    function _addr(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _cfg(address voting_, address ledger_, address staking_) internal view returns (StakingCfg memory) {
        return StakingCfg({
            voting: voting_,
            token: address(unrig),
            asset0: address(a0),
            asset1: address(a1),
            converter: address(0xC0f7),
            ledger: ledger_,
            staking: staking_,
            u0: U0,
            minterIndex: 0
        });
    }

    // ══════════════ Reads (which half is read from which contract) ══════════════

    /// The dividend assets sit in the global ledger: `inject` receives them there and `payReward` pays from there
    function _bal(uint256 a) internal view returns (uint256) {
        return a == 0 ? a0.balanceOf(address(ledger)) : a1.balanceOf(address(ledger));
    }

    function _owedSum(uint256 a) internal view returns (uint256 s) {
        for (uint256 i = 0; i < V.length; ++i) {
            (uint256 o0, uint256 o1) = fund.xOwed(V[i]);
            s += (a == 0 ? o0 : o1) / P;
        }
    }

    function _poolSum(uint256 a) internal view returns (uint256 s) {
        for (uint256 i = 0; i < V.length; ++i) {
            (uint256 q0, uint256 q1) = fund.xPoolOwed(V[i]);
            s += (a == 0 ? q0 : q1) / P;
        }
    }

    function _A1() internal view returns (uint256) {
        (uint256[2] memory A,,) = ledger.xAccNow();
        return A[1];
    }

    /// Settles everyone through real entry points only: `advance` (forwarded by the fund ledger to the global
    /// ledger) + `classifyBallots` (callable for any address)
    function _settleAll() internal {
        fund.advance(type(uint32).max);
        for (uint256 i = 0; i < V.length; ++i) {
            fund.classifyBallots(V[i], type(uint32).max);
        }
    }

    /// The five legs of the exact-equality reconciliation plus the balance on the right, each read separately.
    /// The left-hand terms come from two contracts: `owed` / `poolOwed` from the fund ledger, `carry` / `orphan` /
    /// the release table from the global ledger.
    struct Legs {
        uint256 owedS;
        uint256 poolS;
        uint256 sched;
        uint256 rel;
        uint256 unrel;
        uint256 carryS;
        uint256 orphanS;
        uint256 bal;
    }

    function _legs() internal returns (Legs memory L) {
        _settleAll();
        (, uint256[2] memory carryN, uint256[2] memory orphan) = ledger.xAccNow();
        L.sched = ledger.xSchedTotal(1);
        L.rel = ledger.xRel(1);
        assertLe(L.rel, L.sched, "release prefix sum must not exceed the total scheduled");
        L.owedS = _owedSum(1);
        L.poolS = _poolSum(1);
        L.unrel = L.sched - L.rel;
        L.carryS = carryN[1] / P;
        L.orphanS = orphan[1];
        L.bal = _bal(1);
    }

    /// Settles everyone, then reconciles with the exact-equality form in `FundFlowInvariants.t.sol::_checkI8`.
    /// Returns `lhs − bal` (positive = more on the books than in cash).
    function _gap() internal returns (int256) {
        Legs memory L = _legs();
        return int256(L.owedS + L.poolS + L.unrel + L.carryS + L.orphanS) - int256(L.bal);
    }

    function _logLegs(Legs memory L) internal pure {
        log("leg owed", L.owedS);
        log("leg poolOwed", L.poolS);
        log("leg sched", L.sched);
        log("leg rel", L.rel);
        log("leg unreleased", L.unrel);
        log("leg carry/P", L.carryS);
        log("leg orphan", L.orphanS);
        log("rhs balance", L.bal);
    }

    // ══════════════ Shared scenario (real entry points only, sent by four plain EOAs) ══════════════

    /// Runs steps (1)(2)(3) of `SameSecondCutShrink.t.sol` unchanged; returns `(A(nowTs) after the jump, k)`.
    /// Every non-degeneracy precondition other than the main assertions is asserted here, so each test carries its
    /// own copy.
    /// On return, time is still at "that second" and `stake(X_STAKE)` has been sent.
    function _scenario() internal returns (uint256 aAfter, uint256 k) {
        // -- (1) Bring total stake down to an easy number: only u0's 1000e18 remains --
        for (uint256 i = 1; i < V.length; ++i) {
            uint96 all = uint96(fund.xStakeOf(V[i]));
            vm.prank(V[i]);
            fund.unstake(all, type(uint32).max);
        }
        uint96 rest = uint96(fund.xStakeOf(V[0]) - 1000e18);
        vm.prank(V[0]);
        fund.unstake(rest, type(uint32).max);
        assertEq(uint256(ledger.xCutD()), 1000e18, "precondition: only u0's 1000e18 remains staked");

        // -- (2) Inject 999 wei, wait until it is fully released, then anchor once --
        //    The money goes into the global ledger: in the split layout `StakeLedger` holds both dividend assets
        a1.mint(address(ledger), 999);
        ledger.inject(address(a1));
        vm.warp(block.timestamp + 40 days);
        fund.advance(type(uint32).max);
        vm.prank(V[0]);
        fund.stake(1, type(uint32).max);

        int256 g0 = _gap();
        assertEq(g0, int256(0), "precondition: books equal cash exactly after a clean settlement (zero slack)");

        // -- (3) Same second, same account: unstake to push cut.D below carry, then stake back --
        uint256 aBefore = _A1();
        vm.prank(V[0]);
        fund.unstake(900e18, type(uint32).max); // cut.D: 1000e18+1 → 100e18+1, while carry = 999e18
        aAfter = _A1();
        (, uint256 aPaidAfterUnstake) = fund.xAPaid(V[0]);
        (, uint40 lastAt) = fund.xAcct1(V[0]);

        uint256 cutD = uint256(ledger.xCutD());
        uint256 carry1 = ledger.xCarry(1);
        log("cutD after unstake", cutD);
        log("carry after unstake", carry1);
        log("k = A_after - A_before", aAfter - aBefore);

        // Non-degeneracy preconditions: the jump must really happen, otherwise the assertions below are vacuous
        assertEq(uint256(lastAt), block.timestamp, "precondition: u0 is already marked settled for this second");
        assertGe(
            carry1,
            cutD,
            unicode"precondition: the shrunk cut.D is below carry (otherwise ⌊carry/dNew⌋ = 0 and there is no jump)"
        );
        assertTrue(aAfter > aBefore, "precondition: A did jump within the same second (cut.D shrank)");
        assertTrue(aPaidAfterUnstake < aAfter, "precondition: aPaid is behind A(nowTs)");
        assertEq(
            carry1 / cutD,
            aAfter - aBefore,
            unicode"precondition: the jump is exactly ⌊carry/dNew⌋, the closed form of the first root cause"
        );

        k = aAfter - aBefore;

        // Non-degeneracy precondition: the amount that would be over-credited must be far larger than the
        // reconciliation tolerance, otherwise (b) cannot tell the difference and this test is decoration
        uint256 overCredit = (uint256(X_STAKE) * k) / P;
        log("buggy build would over-credit x*k/P", overCredit);
        assertTrue(
            overCredit > V.length + 1,
            "precondition: the defect's over-credit must far exceed the rounding tolerance, so (b) can tell them apart"
        );

        vm.prank(V[0]);
        fund.stake(X_STAKE, type(uint32).max);
    }

    // ══════════════ Second stage: making the `poolOwed` and `sched − rel` legs live ══════════════

    function _h(uint256 mid, address v, uint8 opt) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), mid, v, opt, SALT));
    }

    /// Same market-opening numbers as `FundFlowInvariants.t.sol` / `CrossLedger.t.sol`: `E = nowTs − 121h`, so
    /// `commitOpen(nowTs, E)` holds (`E+120h ≤ nowTs < E+144h`), `R = E + 168h = nowTs + 47h`, and the key is
    /// `g = per(R)`.
    function _open(uint256 mid, uint256 nowTs) internal returns (uint32 g) {
        markets.setBrief(mid, CREATOR, uint40(nowTs - 121 hours), 3, uint40(nowTs - 200 hours));
        g = uint32(Windows.per(uint256(uint40(nowTs - 121 hours)) + Windows.B168, U0));
    }

    /// In the split layout `StakeFund.previewQuota` does `revert MovedToLens()`, so the allowance can only be asked
    /// of the vote ledger, which is the half that computes it in this layout anyway.
    function _quotaOf(address v, uint256 mid) internal returns (uint256) {
        (,,, uint40 st) = markets.brief(mid);
        return vote.quotaOf(v, mid, st);
    }

    /// Continues from where `_scenario()` stops: builds overlapping windows for "later key voted correctly + earlier
    /// key with zero dividend", brings stake down to `S = Lc`, then moves to after the earlier key's window end and
    /// before the later key's window end.
    /// On return `poolOwed` and `sched − rel` are both non-zero, while `orphan` is still 0 (`cut.D ≠ 0`).
    function _stage2() internal {
        // (b)(c)(d) share this `vm.warp(+1)`: the over-credit materializes in the first settlement after that
        // second
        vm.warp(block.timestamp + 1);

        // Second injection: all of the `ΔA` over the following weeks comes from it, which is what makes
        // `poolOwed = 99·pp·ΔA` non-zero
        a1.mint(address(ledger), INJ2);
        ledger.inject(address(a1));

        // -- Earlier key GB: committed, not revealed ⇒ `_voteState` says LOSS ⇒ `coef = c − X − W = LOSS_AMT` --
        //    (`+4 days` puts the 3-day look-back point of `_quota` after the checkpoint written in step (3), so
        //     `hist` reads the staked amount after (3))
        uint256 t1 = block.timestamp + 4 days;
        vm.warp(t1);
        fund.advance(type(uint32).max);
        GB = _open(1, t1);
        assertGe(_quotaOf(V[0], 1), uint256(LOSS_AMT), "precondition: allowance covers the earlier-key ballot");
        vm.prank(V[0]);
        voting.commit(1, _h(1, V[0], 2), LOSS_AMT, type(uint32).max);
        // Deliberately not revealed: unrevealed ballots classify as LOSS, which is where `coef > 0` comes from

        // -- Later key GA (5 days later): voted correctly ⇒ `W = WIN_AMT`, `coef = 0` --
        uint256 t2 = t1 + 5 days;
        vm.warp(t2);
        fund.advance(type(uint32).max);
        GA = _open(2, t2);
        assertTrue(GA > GB, "precondition: the later key comes after (and so does its window end)");
        assertTrue(
            uint256(GA) < uint256(GB) + 1 + M,
            "precondition: the two keys' windows must overlap so Lc enters the same sub-segment"
        );
        assertGe(_quotaOf(V[0], 2), uint256(WIN_AMT), "precondition: allowance covers the later-key ballot");
        vm.prank(V[0]);
        voting.commit(2, _h(2, V[0], 1), WIN_AMT, type(uint32).max);
        vm.warp(t2 + 1 days);
        fund.advance(type(uint32).max);
        vm.prank(V[0]);
        voting.reveal(2, 1, SALT); // the only reveal ⇒ option 1 wins ⇒ classified WIN

        // -- Classify both keys, then bring stake down to `S = Lc = LOSS_AMT` --
        uint256 t3 = t2 + 4 days;
        vm.warp(t3);
        fund.advance(type(uint32).max);
        fund.classifyBallots(V[0], type(uint32).max);
        _stage2Keys();

        uint96 st = uint96(fund.xStakeOf(V[0]));
        vm.prank(V[0]);
        fund.unstake(st - LOSS_AMT, type(uint32).max); // the held-back amount is exactly coef: floor = LOSS_AMT
        (uint96 stAfter,) = fund.xAcct1(V[0]);
        assertEq(uint256(stAfter), uint256(LOSS_AMT), "precondition: stake is down to S = Lc");
        assertTrue(
            uint256(WIN_AMT) >= uint256(LOSS_AMT), unicode"precondition: S ≤ W, else pp = min(W,S) − cap is still 0"
        );

        // -- Move to after the earlier key's window end: `_stepEnd` writes the zero-dividend share as a re-injection
        //    (the unreleased leg), but stay within period `GB+1+M`; any later and `_scanStart` drops the earlier key
        //    out of the window --
        vm.warp(Windows.bnd(uint256(GB) + 1 + M, U0) + 1 hours);
        fund.advance(type(uint32).max);
        assertTrue(
            block.timestamp < Windows.bnd(uint256(GA) + 1 + M, U0),
            "precondition: later key's window still open (else _tailFlush flushes poolOwed into the re-injection table)"
        );
    }

    /// What the two keys must look like: both `coef` (the zero-dividend share) and `W` (the correctly voted share)
    /// must be non-zero, otherwise `cap = S − Lc` cannot reach 0, `pp` is always 0 and the `poolOwed` leg is dead.
    function _stage2Keys() internal view {
        (uint96 cB, uint96 wB, uint96 xB, bool rB) = fund.xUKey(V[0], GB);
        (uint96 cA, uint96 wA, uint96 xA, bool rA) = fund.xUKey(V[0], GA);
        assertTrue(rB && rA, "precondition: both keys ready (otherwise _settle stops and accrual only runs halfway)");
        assertEq(uint256(cB) - xB - wB, uint256(LOSS_AMT), "precondition: earlier key coef == LOSS_AMT");
        assertEq(uint256(wB), 0, "precondition: earlier key has no correct vote");
        assertEq(uint256(cA) - xA - wA, 0, "precondition: later key all voted correctly, coef is 0");
        assertEq(uint256(wA), uint256(WIN_AMT), "precondition: later key W == WIN_AMT");

        (, uint96 lossR, uint8 started) = ledger.xKeyC(GB);
        assertEq(uint256(lossR), uint256(LOSS_AMT), "precondition: global ledger's lossR equals this account's coef");
        assertEq(uint256(started), 1, "precondition: earlier key has started (_stepStart ran)");
    }

    /// Non-degeneracy preconditions for the five legs at a reconciliation point.
    /// `wantPool` / `wantOrphan`: which of those legs should be live at this point.
    function _assertLegsAlive(Legs memory L, bool wantPool, bool wantOrphan) internal view {
        _logLegs(L);
        assertTrue(L.owedS > 0, unicode"leg 1: Σ⌊owed/P⌋ must be non-zero");
        if (wantPool) assertTrue(L.poolS > 0, unicode"leg 2: Σ⌊poolOwed/P⌋ must be non-zero");
        assertTrue(L.unrel > 0, unicode"leg 3: unreleased (sched − rel) must be non-zero");
        assertTrue(L.carryS > 0, unicode"leg 4: ⌊carry/P⌋ must be non-zero");
        if (wantOrphan) assertTrue(L.orphanS > 0, "leg 5: orphan must be non-zero");

        // Each half of leg 3 is anchored to another source: only the difference enters the equality, and adding the
        // same constant to both halves leaves it unchanged, so the equality alone would pass either way for this leg.
        (uint128 injected,) = ledger.xFlow(1);
        assertEq(
            L.sched,
            uint256(injected) + ledger.xRecTotal(1),
            "leg 3 precondition: total scheduled for release == injected + re-injected"
        );
    }

    // ══════════════ (a): `stake` must move `aPaid` past the jump ══════════════

    /// In the split layout `A` lives in the global ledger and `aPaid` in the fund ledger; this checks exactly that
    /// cross-contract alignment.
    function test_split_stake_must_cross_the_jump() public {
        (uint256 aAfter,) = _scenario();
        (, uint256 aPaidAfterStake) = fund.xAPaid(V[0]);
        log("u0 aPaid after stake", aPaidAfterStake);
        assertEq(
            aPaidAfterStake,
            aAfter,
            "stake must move aPaid past the jump (the defect leaves it before the jump and over-credits x*k/P)"
        );
    }

    // ══════════════ (b): exact-equality reconciliation, books must not exceed cash ══════════════

    /// With `carry/P` and `orphan` included, the conservation check is pinned as an exact equality.
    ///
    /// At this reconciliation point the `owed` / `poolOwed` / `(sched − rel)` / `carry/P` legs are all non-zero;
    /// `orphan` is always 0 here (`cut.D ≠ 0`) and is checked separately by (e); see the file header for why.
    function test_split_books_cannot_exceed_cash() public {
        _scenario();
        _stage2();

        Legs memory L = _legs();
        _assertLegsAlive(L, true, false);

        // The other half of leg 3 is anchored elsewhere too: by now both injections are fully released, and what
        // remains unreleased in the table is exactly the re-injection just written at the earlier key's window end
        // (the zero-dividend share). Together with the assertion in `_assertLegsAlive`, these pin `sched` and `rel`
        // each to a source outside the equality.
        (uint128 injected1,) = ledger.xFlow(1);
        assertEq(L.rel, uint256(injected1), "leg 3 precondition: both injections are fully released by now");
        assertEq(L.unrel, ledger.xRecTotal(1), "leg 3 precondition: unreleased == the re-injection just written");

        int256 g1 = int256(L.owedS + L.poolS + L.unrel + L.carryS + L.orphanS) - int256(L.bal);
        log("gap (abs)", uint256(g1 >= 0 ? uint256(g1) : uint256(-g1)));

        assertTrue(g1 <= int256(0), "books must not exceed cash (with the defect this is +x*k/P)");
        // Tolerance is `-(V.length + 1)`, not widened to `2*V.length+1`: widening would weaken this half for nothing.
        assertTrue(g1 >= -int256(V.length + 1), "books must not fall below cash beyond one rounding floor per account");
    }

    // ══════════════ (c): first half of S′ ══════════════

    /// The whole system has only ever received `999 + INJ2` wei of injections; if the books over-credit, this
    /// sequence ends with 3,600,000 credited from nothing.
    /// In the split layout `injected` / `paidOut` live in the global ledger and `owed` / `poolOwed` in the fund
    /// ledger, so this inequality is itself a cross-contract reconciliation.
    function test_split_S_prime_first_half() public {
        _scenario();
        _stage2();
        _settleAll();

        (uint128 injected, uint128 paidOut) = ledger.xFlow(1);
        uint256 debts = _owedSum(1) + _poolSum(1);
        log("injected", uint256(injected));
        log("debts", debts);
        assertTrue(uint256(injected) > 0, "precondition: something was injected, else both sides are 0");
        assertEq(uint256(paidOut), 0, "precondition: nothing paid out yet (the slack in S' must be exactly zero)");
        assertTrue(
            uint256(injected) < 3_600_000,
            "precondition: injected must be below the defect's over-credit, so (c) can tell the two apart"
        );
        assertLe(uint256(paidOut) + debts, uint256(injected), "S' paid+owed <= injected");
    }

    // ══════════════ (d): `claimReward` must pay out ══════════════

    /// If the books over-credit, this hits `RewardExceedsCredited` (selector `0xc9cab348`) and reverts for good:
    /// `owed[u]` is only decreased by `claimReward`, so once this happens the account can never claim its rewards.
    /// In the split layout the payment is the cross-contract hop `StakeFund._b7PayReward` → `StakeLedger.payReward`,
    /// and the `paidOut + a > injected` check for that payment runs in the global ledger.
    function test_split_claim_must_still_work() public {
        _scenario();
        _stage2();
        _settleAll();

        // Non-degeneracy precondition: this account really has something to claim, otherwise (d) only tests
        // `NothingToClaim`
        (uint256 ow0, uint256 ow1) = fund.xOwed(V[0]);
        assertTrue(ow0 / P > 0 || ow1 / P > 0, "precondition: u0 has really accrued claimable rewards");

        uint256 balBefore = a1.balanceOf(V[0]);
        vm.prank(V[0]);
        (bool ok, bytes memory ret) = address(fund)
            .call(abi.encodeWithSignature("claimReward((bool,bool),uint32)", PayOut(false, false), type(uint32).max));
        if (!ok && ret.length >= 4) {
            log("claimReward revert selector", uint256(uint32(bytes4(ret))));
        }
        assertTrue(ok, "claimReward must pay out (with the defect it reverts with RewardExceedsCredited for good)");
        uint256 claimed = a1.balanceOf(V[0]) - balBefore;
        log("u0 claimed (asset1)", claimed);

        // After the claim both halves of S′ must still hold
        (uint128 injected, uint128 paidOut) = ledger.xFlow(1);
        // The paid-out counter must equal the actual transfers to the wei: otherwise `paidOut` is only covered by
        // two loose inequalities, the second injection widens the slack to 1.6M, and any smaller misrecording slips
        // through
        assertEq(uint256(paidOut), claimed, "paid-out counter must equal the actual transfers to the wei");
        assertLe(uint256(paidOut), uint256(injected), "paid out must not exceed injected (no money out of nothing)");
        assertGe(_bal(1) + uint256(paidOut), uint256(injected), "S' balance+paidOut >= injected");
    }

    // ══════════════ (e): the orphan leg ══════════════

    /// `_accTo` only produces an orphan in its `cut.D == 0` branch: `orphan = dR` (release during a period with
    /// nobody staked, which has no owner and is not yet in the re-injection table). This test clears all stake to 0
    /// while money in the re-injection table is still being released, so `orphan` is non-zero at the reconciliation
    /// point and the fifth leg of the equality really takes part.
    ///
    /// Order matters: first pass the later key's window end (`_stepEnd` subtracts `99·(addW − clipped)` from
    /// `cut.D`), then unstake the last of the stake, so that `cut.D` can reach 0; that unstake also flushes `poolOwed`
    /// into the re-injection table, which is the mutual exclusion "orphan and poolOwed cannot both be non-zero at one
    /// point" (see the file header).
    function test_split_orphan_leg_is_alive() public {
        _scenario();
        _stage2();

        // -- Pass the later key's window end (staying within period `GA+1+M`, so neither key drops out of the
        //    window) --
        vm.warp(Windows.bnd(uint256(GA) + 1 + M, U0) + 1 hours);
        fund.advance(type(uint32).max);
        _settleAll();

        // -- Unstake the last of the stake: `cut.D` goes to zero --
        uint96 st = uint96(fund.xStakeOf(V[0]));
        assertTrue(st > 0, "precondition: there is stake left to unstake, otherwise the next step does nothing");
        vm.prank(V[0]);
        fund.unstake(st, type(uint32).max);
        assertEq(uint256(ledger.xCutD()), 0, "precondition: cut.D really is 0, so the orphan branch is taken");

        // -- Let the money in the re-injection table keep releasing: this release has no owner ⇒ orphan --
        uint256 relBefore = ledger.xRel(1);
        vm.warp(block.timestamp + 3 days);
        fund.advance(type(uint32).max);
        assertTrue(ledger.xRel(1) > relBefore, "precondition: release continued during these days of zero stake");

        Legs memory L = _legs();
        _assertLegsAlive(L, false, true);
        int256 g2 = int256(L.owedS + L.poolS + L.unrel + L.carryS + L.orphanS) - int256(L.bal);
        log("gap with orphan (abs)", uint256(g2 >= 0 ? uint256(g2) : uint256(-g2)));

        assertTrue(g2 <= int256(0), "books must not exceed cash (orphan term included)");
        assertTrue(g2 >= -int256(V.length + 1), "books must not fall below cash beyond one rounding floor per account");

        // Positive control: with the orphan term treated as 0 the equality fails outright, so leg 5 really is compared
        assertTrue(
            int256(L.owedS + L.poolS + L.unrel + L.carryS) - int256(L.bal) < -int256(V.length + 1),
            "with orphan treated as 0 the equality must not balance (otherwise this leg is dead)"
        );
    }
}
