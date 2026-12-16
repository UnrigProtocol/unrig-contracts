// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, MarketsStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {Outcome} from "../../src/Outcome.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";
import {StakingHandler} from "./StakingHandler.sol";
import {Windows} from "../../src/lib/Windows.sol";
import {KeyRaw} from "../../src/interfaces/UnrigTypes.sol";

/// Handler-driven staking invariants: after every step of a random action sequence, all invariant assertions run.
///
/// Only the ones that can be checked without changing state are here (an invariant function must not settle or
/// classify, since that would alter the random sequence itself):
///   `I1`, `I3`, `S′`, `I8` (the `≤` form; a stale `owed` can only be smaller, so it cannot pass falsely),
///   `I4′①` (`lockedQ ≤ stake`), the cross-contract group (tier A checked at any time, tier B once everyone on
///   the key is classified), and SovereignVoting's own checks (`committed == Σ ballot.amount`,
///   `Σ votesOf == revealed`, `topVotes == max votes[o]`).
///
/// The equality form of `I8` needs everyone settled first, which changes state; it lives in the targeted tests in
/// `FundFlowInvariants.t.sol`, not here.
contract StakingInvariantsTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    Outcome o;
    SovereignVoting voting;
    StakingHandler h;

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 constant P = 1e18;
    uint256 U0;

    address[4] V = [address(0xA901), address(0xA902), address(0xA903), address(0xA904)];

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        markets = new MarketsStub();
        unrig = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0 = new ERC20Mock("DAI", "DAI", 18);
        a1 = new ERC20Mock("WETH", "WETH", 18);

        address predicted = _addr(address(this), vm.getNonce(address(this)) + 2);
        stk = new StakingOracleHarness(
            StakingCfg({
                voting: predicted,
                token: address(unrig),
                asset0: address(a0),
                asset1: address(a1),
                converter: address(0xC0f7),
                ledger: address(0),
                staking: address(0),
                u0: U0,
                minterIndex: 0
            })
        );
        o = new Outcome(address(markets), address(admin), predicted);
        voting = new SovereignVoting(address(stk), address(o), U0);
        assertEq(address(voting), predicted, "voting");

        for (uint256 i = 0; i < V.length; ++i) {
            unrig.transfer(V[i], 4_000_000e18);
            vm.startPrank(V[i]);
            unrig.approve(address(stk), type(uint256).max);
            stk.stake(uint96(300_000e18 * (i + 1)), 0);
            vm.stopPrank();
        }

        h = new StakingHandler(stk, voting, markets, unrig, a0, a1, V);

        // Move past the 72-hour lookback before handing over to the random sequence: the allowance uses the balance
        // at `nowTs − 72h`, so otherwise the first few dozen voting actions all fail with a zero allowance
        vm.warp(T0 + 100 hours);
    }

    /// Forge's invariant runner reads this to decide which contracts to call (this project has no forge-std
    /// StdInvariant)
    function targetContracts() public view returns (address[] memory t) {
        t = new address[](1);
        t[0] = address(h);
    }

    function _addr(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    // ══════════════ Invariants ══════════════

    /// I1: `cut.D == Σ stake + 99·Σ_{started, not ended}(addW − clipped)`
    function invariant_cutD() public view {
        uint256 sumStake;
        for (uint256 i = 0; i < V.length; ++i) {
            sumStake += stk.stakeOf(V[i]);
        }

        uint256 boost;
        uint256 pDone = stk.xPDone(); // the last processed boundary, not the period the wall clock is in
        uint256 n = h.nKeys();
        for (uint256 i = 0; i < n; ++i) {
            uint32 g = h.keyIdxAt(i);
            (,, uint8 started) = stk.xKeyC(g);
            if (started == 0) continue; // start not processed yet
            if (pDone >= uint256(g) + 1 + M) continue; // end already processed; boost already removed
            (uint96 addW, uint96 clipped) = stk.xKeyB(g);
            boost += 99 * (uint256(addW) - clipped);
        }
        assertEq(uint256(stk.xCutD()), sumStake + boost, "I1");
    }

    /// I3: `clipped ≤ addW ≤ C`; `lossR ≤ C − addW`
    ///
    /// The first part, `clipped ≤ addW`, holds only for keys that have started: before a key's start is processed
    /// `addW` is not written yet (it is 0), while the not-started branch of `StakingGlobal._applyClips` adds to
    /// `clipped` uncapped (its comment: "deducted as min(clipped, addW) when the key starts"); `_stepStart` then
    /// trims it with `pre = min(clipped, addW)`. The trimmed part changes no amount: `clipped` only enters the
    /// `99·(addW − clipped)` term, and once everyone is ready `Σ(W − min(W, stake)) ≤ Σ W = addW`, so the cap never
    /// binds after the start. Before the start the other two parts read `0 ≤ C` and `0 ≤ C`, which always hold.
    function invariant_key_ledger_bounds() public view {
        uint256 n = h.nKeys();
        for (uint256 i = 0; i < n; ++i) {
            uint32 g = h.keyIdxAt(i);
            (uint96 addW, uint96 clipped) = stk.xKeyB(g);
            (uint96 c, uint96 lossR, uint8 started) = stk.xKeyC(g);
            if (started != 0) assertLe(uint256(clipped), uint256(addW), "I3 clipped <= addW (started)");
            assertLe(uint256(addW), uint256(c), "I3 addW <= C");
            assertLe(uint256(lossR), uint256(c) - addW, "I3 lossR <= C - addW");
        }
    }

    /// Both halves of S′, plus the `≤` form of I8
    function invariant_injected_covers_paid_out_and_owed() public view {
        for (uint256 a = 0; a < 2; ++a) {
            (uint128 injected, uint128 paidOut) = stk.xFlow(a);
            uint256 debts = _owedSum(a) + _poolSum(a);
            assertLe(uint256(paidOut) + debts, uint256(injected), "S' paid + owed <= injected");
            assertGe(_bal(a) + uint256(paidOut), uint256(injected), "S' balance + paid >= injected");

            uint256 sched = stk.xSchedTotal(a);
            uint256 rel = stk.xRel(a);
            assertLe(rel, sched, "released prefix sum <= total scheduled");
            // I8, after settling everyone and classifying everything:
            //   Σ⌊owed/P⌋ + Σ⌊poolOwed/P⌋ + unreleased injections and re-injections + carry/P ≤ balance.
            // This is a `view` and cannot settle first, so `owed` is understated (staleness only shrinks the left
            // side, so it cannot pass falsely); but the `carry/P` term must not be left out. It is non-negative, so
            // including it only tightens the check: the total slack of this inequality is
            // `carry/P + orphan + unsettled accruals`; with `carry/P` included, `orphan + unsettled accruals`
            // remains, still ≥ 0.
            // Why it is needed: over-issuance first eats the carry headroom before going negative, so leaving out
            // `carry/P` would let it eat that much unnoticed.
            uint256 carryP;
            {
                (, uint256[2] memory carryN,) = stk.xAccNow();
                carryP = carryN[a] / P;
            }
            assertLe(debts + (sched - rel) + carryP, _bal(a), "I8 owed + unreleased + carry/P <= balance");
        }
    }

    /// I4′, three parts: ① `lockedQ ≤ stake`; ② for every key that is not ready, `W_g ≤ stake`;
    /// ③ the sum of real losing amounts in windows still in progress ≤ `stake` (real = `c − W − X` on ready keys)
    ///
    /// ② applies to not-ready keys whose lock has not ended (`nowTs < bnd(g+1+M)`, i.e. `Windows.lockEnd(g)`).
    /// In that span `_lockedUpper` reserves `coef = c − X` (`StakingPersonal._coef`: a not-ready key does not
    /// subtract W), which is `≥ W_g`, and `stake` is written only by `stake` / `unstake`, with `unstake` always
    /// leaving at least that much, so `W_g ≤ stake` holds in that span and must not be relaxed.
    ///
    /// After the lock ends it no longer holds: the locked amount reserves only for keys with `nowTs < _lockEnd(g)`
    /// and nothing for a key past its end. `unstake(amount, maxClassify)` passes the budget to
    /// `_settleAndClassify`, which returns `(more, held)`; `unstake` checks only `held` and discards `more`, and
    /// `more` is exactly what comes back when the budget runs out. So a key whose lock has ended and that is only
    /// partly classified can have `W_g > stake`; see
    /// `CrossLedger.t.sol::test_unready_key_after_lockend_without_liquidation`.
    /// In that span `W_g ≤ stake` is not checked, but `W_g ≤ c_g` still is, so the check keeps its teeth.
    ///
    /// ③ follows from ①: for every key with `nowTs < lockEnd(g)`, `_lockedQ` adds exactly `c − X − W`, and ③'s
    /// `realLoss` takes only the ready keys among them, each term equal or smaller, so
    /// `realLoss ≤ lockedQ ≤ stake`; it is not relaxed along with ②.
    function invariant_per_person() public view {
        for (uint256 i = 0; i < V.length; ++i) {
            address u = V[i];
            uint256 st = stk.stakeOf(u);
            assertLe(stk.xLockedQ(u, uint40(block.timestamp)), st, unicode"I4'① lockedQ <= stake");

            uint256 realLoss;
            uint32 tail = stk.xAcct2(u);
            for (uint32 j = 0; j < tail; ++j) {
                KeyRaw memory r = stk.keyAt(u, j);
                if (r.c == 0) continue;
                bool ended = block.timestamp >= Windows.bnd(uint256(r.g) + 1 + M, U0);
                if (!r.ready) {
                    if (ended) {
                        // Lock ended: the locked amount no longer reserves anything; W is only used for the full
                        // catch-up when the key becomes ready late
                        assertLe(uint256(r.W), uint256(r.c), unicode"I4'② after lock end: not-ready key W <= c");
                    } else {
                        assertLe(uint256(r.W), st, unicode"I4'② not-ready key W <= stake (lock not ended)");
                    }
                    continue;
                }
                // Only windows in progress count: once a window ends, its losing amount was handled at the end
                if (ended) continue;
                realLoss += uint256(r.c) - r.W - r.X;
            }
            assertLe(realLoss, st, unicode"I4'③ sum of real losing amounts in open windows <= stake");
        }
    }

    /// Cross-contract: tier A (key started) is checked at any time; tier B (everyone on the key classified) only
    /// once that condition holds
    function invariant_cross_ledger() public view {
        uint256 n = h.nKeys();
        for (uint256 i = 0; i < n; ++i) {
            uint32 g = h.keyIdxAt(i);
            (,, uint8 started) = stk.xKeyC(g);
            if (started == 0) continue;

            (uint96 win, uint96 loss) = voting.periodAgg(g);
            (uint96 addW, uint96 clipped) = stk.xKeyB(g);
            (uint96 c, uint96 lossR,) = stk.xKeyC(g);
            assertEq(uint256(win), uint256(addW), "cross1 periodAgg.win == addW");
            assertEq(uint256(loss), uint256(lossR), "cross2 periodAgg.loss == lossR");
            assertEq(uint256(c), _committedOnKey(g), "cross3 keyC.C == sum committed");

            (uint256 sumW, uint256 sumLoss, uint256 sumClip, bool allReady) = _persons(g);
            if (allReady) {
                assertEq(sumW, uint256(addW), "cross1' sum W == addW");
                assertEq(sumLoss, uint256(lossR), "cross2' sum (c-W-X) == lossR");
            } else {
                assertLe(sumW, uint256(addW), "cross1' can only be smaller before all are classified");
                assertGe(sumLoss, uint256(lossR), "cross2' can only be larger before all are classified");
            }

            // cross5 has a narrower scope than the others: `StakingPersonal._rebaseOps` emits a `ClipOp` only for
            // keys that are ready, have W>0, and satisfy `nowTs < bnd(g+1+M)`. Once the window ends, `_stepEnd`
            // has already removed the boost, and later stake changes must not touch `clipped`; so on a key whose
            // window has ended `clipped` is frozen, and recomputing the cap from the current stake would not match.
            // In return, the sum takes only ready stakers, so it does not wait for everyone to be classified and
            // can be checked at any time.
            if (block.timestamp < Windows.bnd(uint256(g) + 1 + M, U0)) {
                assertEq(sumClip, uint256(clipped), "cross5 clipped (window in progress)");
            }
        }
    }

    /// cross4 and SovereignVoting's own checks
    function invariant_voting_tallies() public view {
        uint256 n = h.nMids();
        for (uint256 i = 0; i < n; ++i) {
            uint256 mid = h.midAt(i);
            (uint96 topVotes, bool tie, uint8 leader, uint96 committed, uint96 revealed) = voting.tallyOf(mid);

            uint256 sumAmt;
            uint256 sumRevealed;
            for (uint256 k = 0; k < V.length; ++k) {
                (uint96 amt, bool rv,) = voting.ballotOf(mid, V[k]);
                sumAmt += amt;
                if (rv) sumRevealed += amt;
                assertEq(uint256(stk.ballotRaw(V[k], mid).amount), uint256(amt), "cross4 ballot amount matches");
            }
            assertEq(uint256(committed), sumAmt, unicode"SovereignVoting committed == Σ ballot.amount");
            assertEq(uint256(revealed), sumRevealed, unicode"SovereignVoting revealed == Σ revealed amount");

            // topVotes == max_o votes[o]; Σ_{o ≤ n} votesOf == revealed
            uint256 mx;
            uint256 sumVotes;
            uint256 nTop;
            for (uint8 opt = 0; opt <= 3; ++opt) {
                uint256 v = voting.votesOf(mid, opt);
                sumVotes += v;
                if (v > mx) {
                    mx = v;
                    nTop = 1;
                } else if (v == mx && v > 0) {
                    nTop += 1;
                }
            }
            assertEq(uint256(topVotes), mx, "topVotes == max votes[o]");
            assertEq(sumVotes, uint256(revealed), unicode"Σ votesOf == revealed");
            if (topVotes > 0) {
                assertTrue(tie == (nTop >= 2), "tie iff at least two options share topVotes");
                if (!tie) {
                    assertEq(voting.votesOf(mid, leader), uint256(topVotes), "leader's votes == topVotes");
                }
            }
        }
    }

    // ───── Helpers ─────

    function _bal(uint256 a) internal view returns (uint256) {
        return a == 0 ? a0.balanceOf(address(stk)) : a1.balanceOf(address(stk));
    }

    function _owedSum(uint256 a) internal view returns (uint256 s) {
        for (uint256 i = 0; i < V.length; ++i) {
            (uint256 o0, uint256 o1) = stk.xOwed(V[i]);
            s += (a == 0 ? o0 : o1) / P;
        }
    }

    function _poolSum(uint256 a) internal view returns (uint256 s) {
        for (uint256 i = 0; i < V.length; ++i) {
            (uint256 q0, uint256 q1) = stk.xPoolOwed(V[i]);
            s += (a == 0 ? q0 : q1) / P;
        }
    }

    function _committedOnKey(uint32 g) internal view returns (uint256 s) {
        uint256 n = h.nMids();
        for (uint256 i = 0; i < n; ++i) {
            uint256 mid = h.midAt(i);
            if (h.keyOf(mid) != g) continue;
            (,,, uint96 committed,) = voting.tallyOf(mid);
            s += committed;
        }
    }

    function _persons(uint32 g) internal view returns (uint256 sumW, uint256 sumLoss, uint256 sumClip, bool allReady) {
        allReady = true;
        for (uint256 i = 0; i < V.length; ++i) {
            KeyRaw memory r = _keyOf(V[i], g);
            if (r.c == 0) continue;
            // The cross1' and cross2' sums cover everyone who voted: for a staker who is not ready, `W` is too small
            // and `c−W−X` too large, which is exactly the direction the two partway inequalities expect
            sumW += r.W;
            sumLoss += uint256(r.c) - r.W - r.X;
            if (!r.ready) {
                allReady = false;
                continue; // the cross5 sum takes only ready stakers: `_rebaseOps` emits no ClipOp for a not-ready key
            }
            uint256 st = stk.stakeOf(V[i]);
            sumClip += uint256(r.W) - (uint256(r.W) < st ? uint256(r.W) : st);
        }
    }

    function _keyOf(address u, uint32 g) internal view returns (KeyRaw memory r) {
        uint32 tail = stk.xAcct2(u);
        for (uint32 j = 0; j < tail; ++j) {
            if (stk.xKeyAt(u, j) == g) return stk.keyAt(u, j);
        }
    }

    // ══════════════ Coverage self-check ══════════════
    //
    // The worst case for a random run is ten thousand steps of nothing but staking and claiming, which never puts
    // the invariants under pressure. This test is not an invariant but a regular test: it runs a fixed sequence by
    // hand to confirm every action goes through; on the random side, `invariant_coverage_is_not_empty` checks the
    // counters at the end.

    function test_every_action_is_reachable() public {
        // Time is set with explicit `vm.warp`: `hWarp` takes bounded random steps and cannot set up the
        // precondition "staked for 72 hours, then vote" (the allowance uses the balance at `nowTs − 72h`)
        vm.warp(T0 + 100 hours);
        h.hInject(0, 2_000e18);
        h.hInject(1, 1e18);

        vm.warp(T0 + 150 hours);
        h.hAdvance(32);
        h.hStake(0, 50_000e18);
        h.hUnstake(1, 10_000e18);
        h.hClaim(0);
        h.hOpenAndCommit(2, 1);

        vm.warp(T0 + 174 hours); // reveal window [commit+23h, commit+47h)
        h.hReveal(2, 0);

        vm.warp(T0 + 150 hours + 9 days);
        h.hAdvance(64);
        h.hClassify(2, 8);
        h.hWarp(1 hours);

        assertTrue(h.hit("inject") >= 2, "inject reachable");
        assertTrue(h.hit("stake") >= 1, "stake reachable");
        assertTrue(h.hit("unstake") >= 1, "unstake reachable");
        assertTrue(h.hit("claim") >= 1, "claim reachable");
        assertTrue(h.hit("commit") >= 1, "commit reachable");
        assertTrue(h.hit("reveal") >= 1, "reveal reachable");
        assertTrue(h.hit("classify") >= 1, "classify reachable");
        assertTrue(h.hit("advance") >= 1, "advance reachable");

        // Every invariant must also hold at the end of this sequence
        _allInvariants();
    }

    /// Non-vacuity proof: the cross-contract checks have two branches, the partway inequalities and the equalities
    /// after full classification. This test drives both branches deterministically and pins that some key really
    /// got addW > 0, so the random runs cannot keep running empty without anyone noticing.
    function test_assertions_are_not_vacuous() public {
        vm.warp(T0 + 150 hours);
        h.hInject(0, 3_000e18);
        h.hInject(1, 2e18);
        h.hVotingRound(0x5A5A5A5A); // the four stakers vote for different options; some of them reveal
        assertTrue(h.hit("commit") > 0, "this round committed");
        assertTrue(h.hit("reveal") > 0, "someone revealed in this round");
        assertTrue(h.nKeys() > 0, "keys recorded");

        // Nothing classified yet: the cross-contract checks take the partway branch
        h.hJumpPastBoundary(0, false); // jump past the key start and advance
        assertTrue(_startedKeys() > 0, "key start processed");
        assertTrue(_boostKeys() > 0, "some key really got addW > 0 (the I1 boost term is not always zero)");
        assertEq(_fullKeys(), 0, "nobody fully classified yet; the inequality branch runs");
        _allInvariants();

        // Classify everyone: the cross-contract checks switch to the equality branch
        for (uint256 i = 0; i < V.length; ++i) {
            h.hClassify(i, 8);
        }
        assertTrue(_fullKeys() > 0, "equality branch reached too");
        _allInvariants();
    }

    function _allInvariants() internal view {
        invariant_cutD();
        invariant_key_ledger_bounds();
        invariant_injected_covers_paid_out_and_owed();
        invariant_per_person();
        invariant_cross_ledger();
        invariant_voting_tallies();
        invariant_coverage_is_not_empty();
    }

    /// After a random run, commit and reveal must have been hit at least once; otherwise the cross-contract checks
    /// are all vacuous
    function invariant_coverage_is_not_empty() public view {
        // Early in a sequence nothing may have been hit yet, so this is lenient: it only requires that if a market
        // was opened for voting, someone actually voted
        if (h.nMids() > 0) assertTrue(h.hit("commit") > 0, "every recorded market was actually voted on");
    }

    /// Forge calls this at the end of every random run. It logs how many times each action actually succeeded, to
    /// show whether this run exercised the voting chain (the cross-contract checks and the I1 boost term are
    /// non-zero only if commit, reveal and classify have all run).
    function afterInvariant() public view {
        log(
            string.concat(
                "[invariants] commit=",
                _u(h.hit("commit")),
                " reveal=",
                _u(h.hit("reveal")),
                " classify=",
                _u(h.hit("classify")),
                " keys=",
                _u(h.nKeys()),
                " started=",
                _u(_startedKeys()),
                " boostKeys=",
                _u(_boostKeys()),
                " fullKeys=",
                _u(_fullKeys())
            )
        );
        // Log only, no assertion: a single random run may never draw the voting action, and failing here would be
        // failing by luck. Non-vacuity is proven by the deterministic test `test_assertions_are_not_vacuous`.
    }

    /// Number of keys on which everyone is fully classified: the three cross-contract equalities are checked only on
    /// such keys, so if this is 0 the equality branch never ran
    function _fullKeys() internal view returns (uint256 c) {
        uint256 n = h.nKeys();
        for (uint256 i = 0; i < n; ++i) {
            uint32 g = h.keyIdxAt(i);
            (,, uint8 st) = stk.xKeyC(g);
            if (st == 0) continue;
            (,,, bool allReady) = _persons(g);
            if (allReady) ++c;
        }
    }

    function _startedKeys() internal view returns (uint256 c) {
        uint256 n = h.nKeys();
        for (uint256 i = 0; i < n; ++i) {
            (,, uint8 st) = stk.xKeyC(h.keyIdxAt(i));
            if (st != 0) ++c;
        }
    }

    /// Number of keys that really got `addW > 0`: the third term of I1 and cross1/cross5 are non-vacuous only
    /// because of these
    function _boostKeys() internal view returns (uint256 c) {
        uint256 n = h.nKeys();
        for (uint256 i = 0; i < n; ++i) {
            (uint96 addW,) = stk.xKeyB(h.keyIdxAt(i));
            if (addW > 0) ++c;
        }
    }
}
