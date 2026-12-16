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
import {Windows} from "../../src/lib/Windows.sol";
import {KeyRaw, BoostKey} from "../../src/interfaces/UnrigTypes.sol";

/// The three ledgers agree: SovereignVoting's tallies, the per-person keys and the global key ledger.
///
/// The equalities have two tiers of preconditions, checked separately:
///   Tier A (the key has started, `nowTs ≥ bnd(g+1)`): only then has `_stepStart` written `keyB`/`keyC`:
///     (1) `SovereignVoting.periodAgg(g).win  == keyB[g].addW`
///     (2) `SovereignVoting.periodAgg(g).loss == keyC[g].lossR`
///     (3) `keyC[g].C == Σ_{markets on key g} SovereignVoting.committed`
///   Tier B (tier A + everyone on the key fully classified): the per-person `W` and `X` only build up as each
///   person calls `classifyBallots`, so they are naturally smaller while classification is half done:
///     (1') `Σ_person W == keyB[g].addW`
///     (2') `Σ_person (c − W − X) == keyC[g].lossR`
///     (5)  `keyB[g].clipped == Σ_person (W − min(W, stake))`
///   At any time:
///     (4) for every ballot, `Staking.ballot.amount == SovereignVoting.ballotOf.amount`
///
/// Midway the monotone inequalities are checked too (`Σ W ≤ addW`, `Σ(c−W−X) ≥ lossR`), so ledgers that only
/// balance at the end cannot slip through.
contract CrossLedgerTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address[4] V = [address(0xE101), address(0xE102), address(0xE103), address(0xE104)];

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;
    bytes32 constant SALT = keccak256("xl");

    uint256[] mids;
    uint32 G; // the key shared by the four markets in this scenario
    uint32 G2; // a second key (keys are independent)
    uint32 G3; // a third key: its window opens midway, which makes Lc jump

    /// How many times tier A and tier B actually ran (so the test cannot pass vacuously on a failed precondition)
    uint256 internal ranA;
    uint256 internal ranB;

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
            unrig.transfer(V[i], 3_000_000e18);
            vm.startPrank(V[i]);
            unrig.approve(address(stk), type(uint256).max);
            stk.stake(uint96(500_000e18 * (i + 1)), 0);
            vm.stopPrank();
        }
    }

    function _addr(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _inject(uint256 amt) internal {
        a0.mint(address(stk), amt);
        stk.inject(address(a0));
    }

    function _h(uint256 mid, address v, uint8 opt) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), mid, v, opt, SALT));
    }

    function _open(uint256 mid, uint256 nowTs) internal {
        markets.setBrief(mid, CREATOR, uint40(nowTs - 121 hours), 3, uint40(nowTs - 200 hours));
        mids.push(mid);
    }

    function _quota(address v, uint256 mid) internal returns (uint256 q) {
        (,,, uint40 st) = markets.brief(mid);
        (bool ok, bytes memory ret) = address(stk)
            .call(abi.encodeWithSignature("previewQuota(address,uint256,uint40,uint32)", v, mid, st, uint32(0)));
        assertFalse(ok, "reverts");
        if (ret.length < 36) return 0;
        assembly { q := mload(add(ret, 0x24)) }
    }

    function _vote(uint256 vi, uint256 mid, uint8 opt, uint96 amt) internal {
        assertGe(_quota(V[vi], mid), amt, "allowance too small; adjust the scenario");
        vm.prank(V[vi]);
        voting.commit(mid, _h(mid, V[vi], opt), amt, 0);
    }

    /// The account's KeyRaw on key g (all zero if it has none)
    function _keyOf(address u, uint32 g) internal view returns (KeyRaw memory r) {
        uint32 tail = stk.xAcct2(u);
        for (uint32 j = 0; j < tail; ++j) {
            if (stk.xKeyAt(u, j) == g) return stk.keyAt(u, j);
        }
    }

    function _started() internal view returns (bool) {
        (,, uint8 s) = stk.xKeyC(G);
        return s != 0;
    }

    function _allReady() internal view returns (bool) {
        for (uint256 i = 0; i < V.length; ++i) {
            KeyRaw memory r = _keyOf(V[i], G);
            if (r.c != 0 && !r.ready) return false;
        }
        return true;
    }

    // ═════ Reconciliation checks ═════

    function _rc(string memory tag) internal {
        _rcBallots(tag); // (4), at any time
        if (!_rcAgg(tag)) return; // tier A
        if (_allReady()) {
            _rcPersons(tag); // tier B
            ranB += 1;
        } else {
            _rcMonotone(tag); // monotone checks while classification is partial
        }
    }

    /// Tier A: (1) (2) (3)
    function _rcAgg(string memory tag) internal returns (bool) {
        if (!_started()) return false;
        (uint96 win, uint96 loss) = voting.periodAgg(G);
        (uint96 addW,) = stk.xKeyB(G);
        (uint96 c, uint96 lossR,) = stk.xKeyC(G);
        assertEq(uint256(win), uint256(addW), string.concat(tag, " 1 periodAgg.win == keyB.addW"));
        assertEq(uint256(loss), uint256(lossR), string.concat(tag, " 2 periodAgg.loss == keyC.lossR"));
        uint256 sumC;
        for (uint256 k = 0; k < mids.length; ++k) {
            (,,, uint96 committed,) = voting.tallyOf(mids[k]);
            sumC += committed;
        }
        assertEq(uint256(c), sumC, string.concat(tag, " 3 keyC.C == sum committed"));
        ranA += 1;
        return true;
    }

    /// Tier B: (1') (2') (5)
    ///
    /// (5) has one more precondition: `StakingPersonal._rebaseOps` only emits a `ClipOp` for a key that is
    /// ready, has W > 0 and satisfies `nowTs < bnd(g+1+M)`. Once the window ends, `_stepEnd` has already removed
    /// the boost and a stake change must no longer touch `clipped`; `clipped` is frozen then, and recomputing the
    /// clip from the current stake would not match. All checkpoints in this test are inside the window; the
    /// precondition is pinned here.
    function _rcPersons(string memory tag) internal view {
        (uint96 addW, uint96 clipped) = stk.xKeyB(G);
        (, uint96 lossR,) = stk.xKeyC(G);
        (uint256 sumW, uint256 sumLoss, uint256 sumClip) = _persons();
        assertEq(sumW, uint256(addW), string.concat(tag, " 1p sum W == keyB.addW"));
        assertEq(sumLoss, uint256(lossR), string.concat(tag, " 2p sum (c-W-X) == keyC.lossR"));
        assertTrue(
            block.timestamp < Windows.bnd(uint256(G) + 1 + M, U0),
            string.concat(tag, " precondition: window not over yet, so clipped still tracks the stake")
        );
        assertEq(sumClip, uint256(clipped), string.concat(tag, " 5 clipped"));
    }

    /// Direction while classification is half done: the winning amount only grows, the losing amount only shrinks
    function _rcMonotone(string memory tag) internal view {
        (uint96 addW,) = stk.xKeyB(G);
        (, uint96 lossR,) = stk.xKeyC(G);
        (uint256 sumW, uint256 sumLoss,) = _persons();
        assertLe(sumW, uint256(addW), string.concat(tag, " sum W <= addW"));
        assertGe(sumLoss, uint256(lossR), string.concat(tag, " sum (c-W-X) >= lossR"));
    }

    /// The three Σ_person quantities: W, the losing amount c−W−X, the clipped amount W−min(W, stake)
    function _persons() internal view returns (uint256 sumW, uint256 sumLoss, uint256 sumClip) {
        for (uint256 i = 0; i < V.length; ++i) {
            KeyRaw memory r = _keyOf(V[i], G);
            if (r.c == 0) continue;
            sumW += r.W;
            sumLoss += uint256(r.c) - r.W - r.X;
            uint256 st = stk.stakeOf(V[i]);
            sumClip += uint256(r.W) - (uint256(r.W) < st ? uint256(r.W) : st);
        }
    }

    /// (4) Every ballot has the same amount on both sides
    function _rcBallots(string memory tag) internal view {
        for (uint256 k = 0; k < mids.length; ++k) {
            for (uint256 i = 0; i < V.length; ++i) {
                (uint96 amt,,) = voting.ballotOf(mids[k], V[i]);
                assertEq(
                    uint256(stk.ballotRaw(V[i], mids[k]).amount), uint256(amt), string.concat(tag, " 4 ballot amount")
                );
            }
        }
    }

    // ══════════════ Scenario ══════════════
    //
    // Four markets on the same key; all four ballot states occur
    // (allowances: #0 50,000, #1 100,000, #2 150,000, #3 200,000):
    //   market 1: #0 40,000 on option 1, #3 200,000 on option 1, #1 90,000 on option 2
    //             → option 1 wins with 240,000, #1 loses 90,000
    //   market 2: #2 140,000 on option 1, sole voter → wins 140,000
    //   market 3: #0 10,000 on option 1, #1 10,000 on option 2 → tie → governance failure, both exempt
    //   market 4: #2 10,000 on option 1, not revealed → topVotes 0 → failure, loses 10,000
    // Total C = 500,000: won 380,000, lost 100,000, exempt 20,000.

    function _play() internal {
        vm.warp(T0 + 80 hours);
        _inject(3_000e18);
        stk.advance(type(uint32).max);
        uint256 nowTs = T0 + 80 hours;

        for (uint256 k = 1; k <= 4; ++k) {
            _open(k, nowTs);
        }
        G = uint32(Windows.per(uint256(uint40(nowTs - 121 hours)) + Windows.B168, U0));

        _vote(0, 1, 1, 40_000e18);
        _vote(3, 1, 1, 200_000e18);
        _vote(1, 1, 2, 90_000e18);
        _vote(2, 2, 1, 140_000e18);
        _vote(0, 3, 1, 10_000e18);
        _vote(1, 3, 2, 10_000e18);
        _vote(2, 4, 1, 10_000e18);
        _rc("after commit");

        vm.warp(nowTs + DELTA);
        stk.advance(type(uint32).max);
        _reveal(0, 1, 1);
        _reveal(3, 1, 1);
        _reveal(1, 1, 2);
        _reveal(2, 2, 1);
        _reveal(0, 3, 1);
        _reveal(1, 3, 2);
        // market 4 is deliberately left unrevealed
        _rc("after reveal");

        vm.warp(nowTs + 9 * DELTA);
        stk.advance(type(uint32).max);
        for (uint256 i = 0; i < V.length; ++i) {
            stk.classifyBallots(V[i], type(uint32).max);
            _rc(string.concat("classify ", _u(i)));
        }
    }

    function _reveal(uint256 vi, uint256 mid, uint8 opt) internal {
        vm.prank(V[vi]);
        voting.reveal(mid, opt, SALT);
    }

    /// The three ledgers agree; also pins the scenario's four totals so it cannot quietly degrade into
    /// "nobody lost"
    function test_cross_ledger_reconciles() public {
        _play();

        (uint96 win, uint96 loss) = voting.periodAgg(G);
        (uint96 addW,) = stk.xKeyB(G);
        (uint96 c, uint96 lossR,) = stk.xKeyC(G);
        assertEq(uint256(c), 500_000e18, "C");
        assertEq(uint256(win), 380_000e18, "winning amount");
        assertEq(uint256(loss), 100_000e18, "losing amount (nonzero, so check (2) is not vacuous)");
        assertEq(uint256(addW), 380_000e18, "addW");
        assertEq(uint256(lossR), 100_000e18, "lossR");

        // all four ballot states really occurred
        (,, uint256 x0) = _one(0);
        (, uint256 l1,) = _one(1);
        assertEq(x0, 10_000e18, "exempt (market 3: tie, governance failure)");
        assertEq(l1, 90_000e18, "lost (market 1: voted with the minority)");

        assertGe(ranA, 1, "tier A ran at least once");
        assertGe(ranB, 1, "tier B ran at least once");
    }

    /// Unstaking below one's own winning amount makes `clipped` nonzero; only then can check (5) catch a defect
    function test_cross_ledger_clipped_after_unstake() public {
        _play();
        (, uint96 clip0) = stk.xKeyB(G);
        assertEq(uint256(clip0), 0, "precondition: nobody clipped yet");

        // #0: W = 40,000, keeps 30,000 → clipped 10,000; #2: W = 140,000, keeps 100,000 → clipped 40,000
        _unstakeTo(0, 30_000e18);
        _rc("unstake 0");
        _unstakeTo(2, 100_000e18);
        _rc("unstake 2");

        (, uint96 clipped) = stk.xKeyB(G);
        assertEq(uint256(clipped), 50_000e18, "clipped == 10,000 + 40,000");
    }

    function _unstakeTo(uint256 vi, uint256 target) internal {
        uint256 cur = stk.stakeOf(V[vi]);
        assertTrue(cur > target, "stake must already be above the target");
        vm.prank(V[vi]);
        stk.unstake(uint96(cur - target), type(uint32).max);
        assertEq(stk.stakeOf(V[vi]), target, "staked amount after unstaking");
    }

    function _one(uint256 i) internal view returns (uint256 w, uint256 loss, uint256 x) {
        KeyRaw memory r = _keyOf(V[i], G);
        return (r.W, uint256(r.c) - r.W - r.X, r.X);
    }

    // ══════════════════ Boost with losing votes outstanding: hand-computed anchors ══════════════════
    //
    // `coef_k = c_k − X_k − (ready_k ? W_k : 0)`, `Lc = Σ_act coef_k`,
    // `v = min(W_g, S − Lc)`, `boost = 99·min(W_g, S − Lc)`,
    // `clipped = 99·min(W_g, S) − boost`, `totalWeight = (stake − Lc) + ghost + Σ boost`.
    //
    // Expected values come only from these formulas: `_expBoost` below is written from the lines above. It is not
    // copied from `StakingPersonal._boostOne` and does not call `SettleOracle`: that is a reference implementation
    // derived from the same source as the code under test, so using it for expected values would share its errors.
    // The `test_anchor_*` tests pin these lines again with hand-computed numbers.

    /// The expected-value formula (four lines), shared by both groups of tests
    function _expBoost(uint256 S, uint256 W_, uint256 Lc)
        internal
        pure
        returns (uint256 boost, uint256 clipped, uint256 tw)
    {
        uint256 cap = S > Lc ? S - Lc : 0; // S − Lc
        boost = 99 * (W_ < cap ? W_ : cap); // v = min(W_g, S − Lc)
        clipped = 99 * (W_ < S ? W_ : S) - boost;
        tw = cap + boost; // totalWeight (single key)
    }

    /// The no-Lc variant: writes `S − Lc` as `S` (ignores the part of the stake held by losing votes).
    /// It is a helper rather than arithmetic inside the assertions so that both groups share it, and to avoid a
    /// solc pitfall: a ternary on two integer literals has type uint8, so `99 * 100` overflows on the spot.
    function _expBoostNoLc(uint256 S, uint256 W_, uint256 Lc) internal pure returns (uint256 boost, uint256 tw) {
        boost = 99 * (W_ < S ? W_ : S); // missing − Lc
        tw = (S > Lc ? S - Lc : 0) + boost;
    }

    /// No chain state, no implementation: plugs hand-computed numbers straight into `_expBoost`.
    /// If this fails, the formula was copied wrong and every end-to-end expected value below is void.
    function test_anchor_A() public pure {
        // Example A: stake 150, 100 voted correctly, then the same amount (100) voted wrong
        (uint256 b, uint256 c, uint256 tw) = _expBoost(150, 100, 100);
        assertEq(tw, 5_000, "ex A: own weight 50 + 99x50 = 5,000");
        assertEq(c, 4_950, "ex A: clipped 99x50 = 4,950");
        assertEq(b, 4_950, "ex A: effective boost");
        assertEq(tw, 100 * 50, "ex A: closed form 100x(S-Lc)");
    }

    /// The no-Lc variant of example A (S − Lc written as S): 50 + 99x100 = 9,950, which must differ from 5,000
    function test_anchor_A_no_Lc_differs() public pure {
        (uint256 b,, uint256 tw) = _expBoost(150, 100, 100);
        (uint256 bNoLc, uint256 twNoLc) = _expBoostNoLc(150, 100, 100);
        assertEq(twNoLc, 9_950, "no-Lc variant gives 9,950");
        assertEq(bNoLc, 9_900, "no-Lc variant boost 99x100");
        assertTrue(twNoLc != tw, "weights must differ, otherwise these anchors cannot tell the variants apart");
        assertTrue(bNoLc != b, "boosts must differ too");
    }

    /// Example C: stake 1,000, W = 600; segment [7,11) has L = 300, segment [11,33) has L = 500
    function test_anchor_C() public pure {
        (uint256 b, uint256 c, uint256 tw) = _expBoost(1_000, 600, 500);
        assertEq(b, 49_500, "ex C: [11,33) boost 99x500 = 49,500");
        assertEq(c, 9_900, "ex C: clipped 99x100 = 9,900");
        assertEq(tw, 100 * 500, "ex C: closed form");
        (uint256 b1,,) = _expBoost(1_000, 600, 300);
        assertEq(b1, 99 * 600, "ex C: in [7,11) F=700>=600, boost unchanged");
    }

    /// Example D: stake 1,000, 100 voted correctly, 100 voted wrong → F = 900 >= 100: not capped, fast path
    function test_anchor_D() public pure {
        (uint256 b, uint256 c, uint256 tw) = _expBoost(1_000, 100, 100);
        assertEq(tw, 10_800, "ex D: weight 900 + 9,900 = 10,800");
        assertEq(c, 0, "ex D: nothing clipped (fast path)");
        assertEq(b, 9_900, "boostD");
        assertTrue(tw != 100 * 900, "ex D: not capped, so must not equal the closed form");
    }

    /// Keys are capped independently: 99x100 = 9,900.
    /// Mutually exclusive use of the stake. The example: stake 150, holding 100 voted correctly (key a) and 50
    /// (key b) at the same time, then voting 100 wrong
    /// → `Lc = 100`, `F = 50`, `99×[min(100,50) + min(50,50)] = 99×100 = 9,900`.
    ///
    /// This must not be written as `_expBoost(150, 100, 0)`: the number is also 9,900 but the mechanism is
    /// entirely different. With `Lc = 0` the cap is bypassed completely, and the no-Lc variant, the cap-on-the-total
    /// variant and the fully uncapped variant all give 9,900, so that version could tell none of them apart.
    function test_anchor_mutually_exclusive_stake() public pure {
        // Group 1: lose 100
        (uint256 ba,,) = _expBoost(150, 100, 100);
        (uint256 bb,,) = _expBoost(150, 50, 100);
        assertEq(ba + bb, 9_900, unicode"two keys total 99×[min(100,50)+min(50,50)]");
        assertEq(ba, 4_950, "key a capped at F = 50");
        assertEq(bb, 4_950, "key b equals F exactly, not capped");

        // Group 2: replace "lose 100" with "unstake to 50"; same result
        (uint256 ca,,) = _expBoost(50, 100, 0);
        (uint256 cb,,) = _expBoost(50, 50, 0);
        assertEq(ca + cb, ba + bb, "both paths cost the same");

        // no-Lc variant (Lc not subtracted): 99×[min(100,150)+min(50,150)] = 99×150 = 14,850
        (uint256 ua,) = _expBoostNoLc(150, 100, 100);
        (uint256 ub,) = _expBoostNoLc(150, 50, 100);
        assertEq(ua + ub, 14_850, "no-Lc variant gives 14,850");
        assertTrue(ua + ub != ba + bb, "differs from the no-Lc variant");

        // Cap-on-the-total variant: 99×min(100+50, 50) = 99×50 = 4,950
        uint256 agg = 99 * 50;
        assertTrue(agg != ba + bb, "differs from capping the total (off by 2x)");
    }

    /// Scenario: the same person votes both correctly and wrong on the same key, then unstakes to
    /// `S − Lc < W`; only then can the `Lc` term catch a defect.
    ///
    /// Key G (two markets):
    ///   V[3] 200,000 on option 1 (wins); V[1] 90,000 on option 2 (loses);
    ///   V[1] 91,000 on option 1 (wins); V[2] 140,000 on option 1 (wins, control)
    ///   → V[1]: c=181,000, W=91,000, X=0 ⇒ coef = 90,000 = Lc
    ///   → V[2]: c=140,000, W=140,000 ⇒ coef = 0 (the unclipped path)
    /// Key G2 (one market five days later): V[1] 50,000 on option 1 (wins) ⇒ coef = 0, a second boosted key
    /// Finally V[1] unstakes to 150,000 ⇒ F = S − Lc = 60,000: key G (91,000) is capped, key G2 (50,000) is not.
    function _playLc() internal {
        vm.warp(T0 + 80 hours);
        _inject(3_000e18);
        stk.advance(type(uint32).max);
        uint256 nowTs = T0 + 80 hours;

        _open(1, nowTs);
        _open(2, nowTs);
        G = uint32(Windows.per(uint256(uint40(nowTs - 121 hours)) + Windows.B168, U0));

        _vote(3, 1, 1, 200_000e18);
        _vote(1, 1, 2, 90_000e18);
        _vote(1, 2, 1, 91_000e18);
        _vote(2, 2, 1, 140_000e18);

        vm.warp(nowTs + DELTA);
        stk.advance(type(uint32).max);
        _reveal(3, 1, 1);
        _reveal(1, 1, 2);
        _reveal(1, 2, 1);
        _reveal(2, 2, 1);

        // Second period: G2 = G + 5; both windows span M = 30 periods, so they necessarily overlap
        uint256 nowU2 = nowTs + 5 * DELTA;
        vm.warp(nowU2);
        stk.advance(type(uint32).max);
        _open(3, nowU2);
        G2 = uint32(Windows.per(uint256(uint40(nowU2 - 121 hours)) + Windows.B168, U0));
        assertTrue(G2 > G, "G2 must come after G");
        assertTrue(uint256(G2) < uint256(G) + M, "windows must overlap, otherwise the per-key test is vacuous");
        _vote(1, 3, 1, 50_000e18); // not saturated (50,000 < F = 60,000): if both keys were saturated,
        // bA == bB and variants such as "99·F per key" or "W swapped between keys" could not be told apart

        vm.warp(nowU2 + DELTA);
        stk.advance(type(uint32).max);
        _reveal(1, 3, 1);

        vm.warp(nowU2 + 9 * DELTA);
        stk.advance(type(uint32).max);
        for (uint256 i = 0; i < V.length; ++i) {
            stk.classifyBallots(V[i], type(uint32).max);
        }

        _unstakeTo(1, 150_000e18);
    }

    /// `previewBoost` of the single-contract layout (returns its result via revert)
    function _pvBoost(address u)
        internal
        returns (BoostKey[] memory keys, bool held, uint40 stopAt, uint256 tw, uint256 p0, uint256 p1)
    {
        (bool ok, bytes memory ret) = address(stk).call(abi.encodeWithSignature("previewBoost(address)", u));
        assertFalse(ok, "previewBoost must return via revert");
        bytes memory body;
        assembly {
            body := add(ret, 4)
            mstore(body, sub(mload(ret), 4))
        }
        (keys, held, stopAt, tw, p0, p1) = abi.decode(body, (BoostKey[], bool, uint40, uint256, uint256, uint256));
    }

    /// Recomputes an account's Lc from raw slots as `coef_k = c_k − X_k − (ready_k ? W_k : 0)`
    function _lcOf(address u, uint32[2] memory gs) internal view returns (uint256 lc) {
        for (uint256 t = 0; t < gs.length; ++t) {
            KeyRaw memory r = _keyOf(u, gs[t]);
            if (r.c == 0) continue;
            // `act` requires the window to contain nowTs; summing unconditionally would overcount
            // as soon as the scenario is changed so that some key's window has ended
            if (
                block.timestamp < Windows.bnd(uint256(gs[t]) + 1, U0)
                    || block.timestamp >= Windows.bnd(uint256(gs[t]) + 1 + M, U0)
            ) continue;
            lc += uint256(r.c) - r.X - (r.ready ? r.W : 0);
        }
    }

    /// `totalWeight` as specified: `stake − Lc` + `Σ boost`.
    function _expTw(address u, uint256 lc, uint256 sumBoost) internal view returns (uint256) {
        (uint96 stake_,) = stk.xAcct1(u);
        uint256 oneX = uint256(stake_) > lc ? uint256(stake_) - lc : 0;
        return oneX + sumBoost;
    }

    function _keyIn(BoostKey[] memory ks, uint32 g) internal pure returns (BoostKey memory) {
        for (uint256 i = 0; i < ks.length; ++i) {
            if (ks[i].g == g) return ks[i];
        }
        revert("key not in preview");
    }

    /// `Lc` really cuts the boost. Changing it to the no-Lc variant (`99·min(W, S)`) must make this fail.
    function test_lc_clips_boost() public {
        _playLc();

        // ── Fixture preconditions, each pinned (no silent degradation) ──
        KeyRaw memory k1 = _keyOf(V[1], G);
        assertEq(uint256(k1.c), 181_000e18, "V1 committed amount on key G");
        assertEq(uint256(k1.W), 91_000e18, "V1 correctly voted amount W");
        assertEq(uint256(k1.X), 0, "V1 has no exempt amount");
        assertTrue(k1.ready, "V1's key must be ready, otherwise it gets no boost");
        assertEq(uint256(k1.c) - k1.W - k1.X, 90_000e18, "V1 losing amount; this is Lc");

        (uint96 stake_,) = stk.xAcct1(V[1]);
        assertEq(uint256(stake_), 150_000e18, "staked amount after unstaking");

        uint256 S = uint256(stake_);
        uint256 Lc = _lcOf(V[1], [G, G2]);
        assertEq(Lc, 90_000e18, "Lc = 90,000 (G2 all correct, coef 0)");
        assertTrue(uint256(k1.W) > S - Lc, unicode"precondition: W > S − Lc, else capping is not exercised");

        // ── Compare with the expected formula, to the wei ──
        (BoostKey[] memory ks,,, uint256 tw,,) = _pvBoost(V[1]);
        BoostKey memory bg = _keyIn(ks, G);
        (uint256 eB, uint256 eC,) = _expBoost(S, k1.W, Lc);
        assertEq(bg.W, uint256(k1.W), "W");
        assertEq(bg.boost, eB, unicode"boost == 99·min(W, S−Lc)");
        assertEq(bg.clipped, eC, unicode"clipped == 99·min(W, S) − boost");

        assertEq(eB, 99 * 60_000e18, "effective boost = 99 x 60,000");
        assertEq(eC, 99 * 91_000e18 - 99 * 60_000e18, "clipped = 99 x 31,000");

        // ── What the no-Lc variant would give: must differ from the correct value ──
        (uint256 bNoLc, uint256 twNoLc) = _expBoostNoLc(S, k1.W, Lc);
        assertEq(bNoLc, 99 * 91_000e18, "no-Lc variant boost 99x91,000");
        assertTrue(bNoLc != eB, "the no-Lc variant must differ from the correct value");
        // Total weight over both keys under a no-Lc implementation
        uint256 twNoLcBoth = (S - Lc) + 99 * uint256(k1.W) + 99 * uint256(_keyOf(V[1], G2).W);
        assertTrue(twNoLcBoth != tw, "no-Lc total weight over both keys must also differ from the correct value");
        twNoLc; // the single-key value is kept only for the readability of the assertEq above
    }

    /// Control: the same scenario's `Lc == 0`, unclipped path.
    /// Without it, if the test above fails one cannot tell a wrong formula from a broken scenario.
    function test_no_clip_control() public {
        _playLc();

        KeyRaw memory k2 = _keyOf(V[2], G);
        assertEq(uint256(k2.W), 140_000e18, "V2 voted all correctly");
        assertEq(uint256(k2.c), 140_000e18, "V2 has no losing votes");
        (uint96 stake2,) = stk.xAcct1(V[2]);
        uint256 S2 = uint256(stake2);
        uint256 Lc2 = _lcOf(V[2], [G, G2]);
        assertEq(Lc2, 0, "the control's Lc must be 0");
        assertTrue(uint256(k2.W) < S2 - Lc2, "precondition: not capped");

        (BoostKey[] memory ks,,, uint256 tw2,,) = _pvBoost(V[2]);
        BoostKey memory bg = _keyIn(ks, G);
        (uint256 eB, uint256 eC, uint256 eTw) = _expBoost(S2, k2.W, Lc2);
        assertEq(bg.boost, eB, unicode"not capped: boost == 99·W");
        assertEq(bg.boost, 99 * 140_000e18, "= 99 x 140,000");
        assertEq(bg.clipped, 0, "not capped: nothing clipped");
        eTw; // the single-key closed form is kept for readability; compared below as stake − Lc + Σboost
        assertEq(tw2, _expTw(V[2], Lc2, bg.boost), "totalWeight per the specified formula");
        assertTrue(tw2 != 100 * (S2 - Lc2), "not capped, so must not equal the closed form");

        // ── The control must also take the fast path and leave `poolOwed` unchanged ──
        // The checks above read `previewBoost`, and `_boostKeys` / `_boostOne` have no fast/slow distinction,
        // so reading the preview neither reaches the fast path nor checks poolOwed. This part checks it on the
        // settlement side.
        assertTrue(uint256(k2.W) + Lc2 <= S2, "precondition: Hmax + Lmax <= S, so _settle takes the fast path");
        _fastPathControl(V[2], S2, uint256(k2.W));
    }

    /// Fast-path control: for an account with `Lc == 0` and `Hmax + Lmax ≤ S`, one settlement must
    /// clip nothing, and the credit is exactly `(stake + 99·min(W,S))·ΔA`.
    function _fastPathControl(address u, uint256 S, uint256 w) internal {
        _inject(5_000e18);
        stk.advance(type(uint32).max);
        vm.warp(block.timestamp + 2 * DELTA);
        stk.advance(type(uint32).max);

        (uint256 oA,) = stk.xOwed(u);
        (uint256 pA,) = stk.xPoolOwed(u);
        (uint256 apA,) = stk.xAPaid(u);
        uint256[2] memory aN = stk.xSync();
        uint256 d = aN[0] - apA;
        assertTrue(d > 0, "precondition: the accumulator really advanced");
        assertFalse(stk.xSettle(u, aN, uint40(block.timestamp)), "must not be held");
        (uint256 oB,) = stk.xOwed(u);
        (uint256 pB,) = stk.xPoolOwed(u);

        assertEq(pB - pA, 0, "the fast path clips nothing: poolOwed unchanged");
        assertEq(oB - oA, (S + 99 * (w < S ? w : S)) * d, unicode"fast-path credit = (stake + 99·min(W,S))·ΔA");
    }

    /// Kind 2 (re-injection of a clipped boost) must be recorded in the current period, not the next one.
    ///
    /// Before writing the cut, `StakingGlobal._writeCutB4` puts the `_poolAmt(u)` amount (owed back to the pool)
    /// into the release table: `_appendRec(a, g, flushAmt[a], 2, from)` with `g = per(nowTs)`. An implementation
    /// that used `g + 1` would start this amount's 30-day release one period late, releasing one day's worth less in
    /// the current period, while the personal-side deduction happens in the current period: the two sides would
    /// be out of step.
    ///
    /// ═════ Why the test in `StakingIgnoresAdmin.t.sol` does not catch this ═════
    ///
    /// `StakingIgnoresAdmin.t.sol`'s `test_RewardRecycled_idle_release_reconciles_with_rec` already reconciles
    /// `RewardRecycled` with the rec table, but it produces kind 1 (orphan re-injection while nothing is staked);
    /// the other two kinds (0 end-of-window re-injection, 2 clipped boost) need longer timelines. This test covers
    /// kind 2.
    ///
    /// More importantly, that test asserts `entryRaw(...).key == keySeen` (the period in the event). The event and
    /// the table come from the same `_appendRec(a, g, …)` call, so changing it to `g + 1` moves both and that
    /// assertion still passes. Here the expected value is not taken from the implementation: the test compares
    /// against `expKey`, which it computes itself as `(nowTs − U0) / DELTA`.
    function test_RewardRecycled_kind2_lands_in_the_current_period() public {
        _playLc();

        // Let poolOwed build up (`po[a] += m.pl[a]` in `StakingPersonal._tailAdd`; produced only on the slow path)
        vm.warp(block.timestamp + 3 * DELTA);
        stk.advance(type(uint32).max);
        stk.classifyBallots(V[1], type(uint32).max);

        (uint256 p0, uint256 p1) = stk.xPoolOwed(V[1]);
        assertTrue(
            p0 >= 1e18,
            "non-degenerate: poolOwed must reach one whole unit, else _poolAmt returns 0 and nothing is tested"
        );

        uint32 nRec0 = stk.assetRaw(0).nRec;
        uint256 expKey = (block.timestamp - U0) / DELTA; // computed independently, not taken from the event

        vm.prank(V[1]);
        stk.unstake(1, type(uint32).max); // via _applyCut → _b4WriteCut → _appendRec(kind 2)

        uint32 nRec = stk.assetRaw(0).nRec;
        assertTrue(nRec > nRec0, "precondition: the rec table really gained a new entry");
        assertEq(
            uint256(stk.entryRaw(0, true, nRec).key),
            expKey,
            "pin: the kind 2 re-injection is recorded in the current period per(nowTs), not the next"
        );

        (uint256 q0, uint256 q1) = stk.xPoolOwed(V[1]);
        assertTrue(q0 < p0, "precondition: the whole-unit part was really flushed (the remainder stays)");
        assertEq(q0, p0 % 1e18, "whole units are flushed; exactly the remainder stays");
        assertEq(q1, p1 % 1e18, "same for asset 1");
    }

    /// Each key is capped independently. Capping ΣW as a whole must make this fail.
    function test_per_key_cap_is_independent() public {
        _playLc();

        KeyRaw memory a = _keyOf(V[1], G);
        KeyRaw memory b = _keyOf(V[1], G2);
        assertEq(uint256(b.W), 50_000e18, "second key's correctly voted amount");
        assertEq(uint256(b.c) - b.W - b.X, 0, "second key has no losing votes, coef 0");

        (uint96 stake_,) = stk.xAcct1(V[1]);
        uint256 S = uint256(stake_);
        uint256 Lc = _lcOf(V[1], [G, G2]);
        uint256 F = S - Lc;
        assertEq(F, 60_000e18, "F");
        // One saturated, one not: if both keys were saturated, bA == bB and variants such as
        // "99·F per key" or "W swapped between keys" could not be told apart.
        assertTrue(uint256(a.W) > F, "precondition: key G is capped");
        assertTrue(uint256(b.W) < F, "precondition: key G2 is not capped; each regime occurs once");

        (BoostKey[] memory ks,,, uint256 tw,,) = _pvBoost(V[1]);
        assertEq(ks.length, 2, "both keys are inside their windows");
        assertEq(_keyIn(ks, G).W, uint256(a.W), "key G's W not mixed up");
        assertEq(_keyIn(ks, G2).W, uint256(b.W), "key G2's W not mixed up");

        (uint256 bA,,) = _expBoost(S, a.W, Lc);
        (uint256 bB,,) = _expBoost(S, b.W, Lc);
        assertEq(bA, 99 * 60_000e18, "key G capped at F");
        assertEq(bB, 99 * 50_000e18, "key G2 takes its own W, not F");
        assertTrue(bA != bB, "the two boosts must differ, otherwise a mix-up would go undetected");
        assertEq(_keyIn(ks, G).boost, bA, "key G capped independently");
        assertEq(_keyIn(ks, G2).boost, bB, "key G2 capped independently");

        assertEq(tw, _expTw(V[1], Lc, bA + bB), unicode"totalWeight as specified: stake − Lc + Σboost");
        assertEq(tw, 60_000e18 + 99 * 60_000e18 + 99 * 50_000e18, "= 10,950,000");

        // Variant 1: cap on the total
        uint256 sw = uint256(a.W) + b.W;
        uint256 agg = F + 99 * (sw < F ? sw : F);
        assertTrue(agg != tw, "differs from capping the total");
        // Variant 2: 99·F per key (drops min(·, W_g) entirely)
        assertTrue(F + 99 * F + 99 * F != tw, unicode"differs from 99·F per key");
    }

    struct Probe {
        uint256 o0;
        uint256 o1;
        uint256 p0;
        uint256 p1;
        uint256 ap0;
        uint256 ap1;
        uint256 S;
        uint256 Lc;
        uint256 cap;
        uint256 mm;
        uint256 pp;
        uint256 dA0;
        uint256 dA1;
    }

    function _snap(address u) internal view returns (Probe memory q) {
        (q.o0, q.o1) = stk.xOwed(u);
        (q.p0, q.p1) = stk.xPoolOwed(u);
        (q.ap0, q.ap1) = stk.xAPaid(u);
    }

    /// Computes from the expected formula the mm (own boost amount) and pp (clipped amount) of V[1]'s two keys
    function _mmpp(Probe memory q) internal view {
        (uint96 stake_,) = stk.xAcct1(V[1]);
        q.S = uint256(stake_);
        q.Lc = _lcOf(V[1], [G, G2]);
        q.cap = q.S > q.Lc ? q.S - q.Lc : 0;
        uint256 wa = _keyOf(V[1], G).W;
        uint256 wb = _keyOf(V[1], G2).W;
        q.mm = (wa < q.cap ? wa : q.cap) + (wb < q.cap ? wb : q.cap);
        q.pp = (wa < q.S ? wa : q.S) + (wb < q.S ? wb : q.S) - q.mm;
    }

    /// The money path.
    ///
    /// The three tests above read `previewBoost`, whose `totalWeight` is display only ("not used in any amount").
    /// What actually distributes money is `_settle`'s slow path `_segSplit`, a separate implementation.
    ///
    /// This test settles once over a clean span that crosses no key boundary and checks each side:
    ///   own credit      `Δowed == (S − Lc + 99·Σ min(W_g, S−Lc)) · ΔA`   ← i.e. totalWeight·ΔA
    ///   clipped credit  `ΔpoolOwed == 99·Σ (min(W_g,S) − min(W_g,S−Lc)) · ΔA`
    /// Adding the two gives I10: own boost + clipped == `99·min(W_g, sEff)·ΔA`.
    /// `mm` and `pp` are computed in the test from the formula, without reading the implementation or calling
    /// `SettleOracle`.
    function test_settle_credits_match_spec() public {
        _playLc();

        _inject(5_000e18);
        stk.advance(type(uint32).max);
        vm.warp(block.timestamp + 2 * DELTA);
        stk.advance(type(uint32).max);

        Probe memory a = _snap(V[1]);
        _mmpp(a);
        assertEq(a.S, 150_000e18, "S");
        assertEq(a.Lc, 90_000e18, "Lc");
        assertEq(a.cap, 60_000e18, unicode"F = S − Lc");
        assertEq(a.mm, 110_000e18, unicode"Σ min(W_g, F) = 60,000 (capped) + 50,000 (not capped)");
        assertEq(a.pp, 31_000e18, unicode"Σ clipped = (91,000−60,000) + (50,000−50,000)");
        assertTrue(a.pp > 0, "precondition: something must really be clipped, otherwise the test is vacuous");

        // The "no key boundary crossed" precondition must be asserted, not left to the scenario:
        // both keys' windows must cover all of [lastAt, nowTs), so that `_points` gives only the two ends and
        // there is a single sub-segment.
        {
            (, uint40 lastAt) = stk.xAcct1(V[1]);
            uint32[2] memory gs = [G, G2];
            for (uint256 i = 0; i < 2; ++i) {
                assertTrue(
                    Windows.bnd(uint256(gs[i]) + 1, U0) <= uint256(lastAt),
                    "precondition: the key's window starts before the settled span"
                );
                assertTrue(
                    block.timestamp < Windows.bnd(uint256(gs[i]) + 1 + M, U0),
                    "precondition: the key's window ends after the settled span"
                );
            }
        }

        uint256[2] memory aNow = stk.xSync();
        a.dA0 = aNow[0] - a.ap0;
        a.dA1 = aNow[1] - a.ap1;
        assertTrue(a.dA0 > 0, "precondition: the accumulator really advanced");

        bool held = stk.xSettle(V[1], aNow, uint40(block.timestamp));
        assertFalse(held, "precondition: not held (no unready key)");
        Probe memory b = _snap(V[1]);

        // ── Own side: totalWeight · ΔA ──
        assertEq(b.o0 - a.o0, (a.cap + 99 * a.mm) * a.dA0, unicode"Δowed0 == (S−Lc + 99·Σmin(W,S−Lc))·ΔA");
        assertEq(b.o1 - a.o1, (a.cap + 99 * a.mm) * a.dA1, unicode"Δowed1 same formula");

        // ── Clipped side: what Lc cuts off is not lost; it goes into poolOwed ──
        assertEq(b.p0 - a.p0, 99 * a.pp * a.dA0, unicode"ΔpoolOwed0 == 99·Σ(min(W,S)−min(W,S−Lc))·ΔA");
        assertEq(b.p1 - a.p1, 99 * a.pp * a.dA1, unicode"ΔpoolOwed1 same formula");

        // ── I10: the two sides add up to 99·Σ min(W_g, sEff)·ΔA, plus the 1x term ──
        uint256 wa = _keyOf(V[1], G).W;
        uint256 wb = _keyOf(V[1], G2).W;
        uint256 sumMinWS = (wa < a.S ? wa : a.S) + (wb < a.S ? wb : a.S);
        assertEq(sumMinWS, 141_000e18, unicode"Σ min(W_g, S) = 91,000 + 50,000");

        // I10 per key.
        // Equal sums on both sides are not enough: `_mmpp` builds `pp` as `Σmin(W,S) − mm`, so that equality is
        // an identity the test constructs itself; it always holds and can never fail on its own.
        // Comparing `boost` and `clipped` per key from `previewBoost` is what actually checks the implementation.
        {
            (BoostKey[] memory ks,,,,,) = _pvBoost(V[1]);
            assertEq(ks.length, 2, "two keys");
            for (uint256 i = 0; i < ks.length; ++i) {
                uint256 w = ks[i].W;
                assertEq(
                    ks[i].boost + ks[i].clipped,
                    99 * (w < a.S ? w : a.S),
                    unicode"I10: own boost + clipped == 99·min(W_g, sEff) (per key)"
                );
            }
        }

        // The slow path really ran: Hmax + Lmax = 91,000 + 90,000 = 181,000 > S = 150,000
        assertTrue(uint256(wa) + a.Lc > a.S, "precondition: must take the slow path (the fast path ignores Lc)");
    }

    // ══════════════ Lc jumps inside the window: the slow path must recompute it per sub-segment ══════════════
    //
    // The shape of example C: in `[7,11)` `L = 300`, `F = 700 ≥ 600`, boost unchanged;
    // in `[11,33)` `L = 500`, `F = 500`, boost cut to `99×500`.
    //
    // The point is why `Lc` changes midway: not because of anything being unrevealed, but because the third
    // key's window only opens at that moment. `_inSeg(g, x, y)` requires `bnd(g+1) ≤ x ∧ y ≤ bnd(g+1+M)`, so each
    // sub-segment has a different set of active keys, and `Lc = Σ_act coef_k` changes with it.
    //
    // This is the only test that catches an implementation whose slow path treats `Lc` as a constant:
    // `test_settle_credits_match_spec` spans a single clean sub-segment, so hoisting `Lc` out of the loop and
    // computing it once would still pass it.

    /// Scenario: V[1] leaves one key in each of three staggered periods
    ///   `G`  correct 100,000   ⇒ coef = 0
    ///   `G2` wrong    90,000   ⇒ coef = 90,000
    ///   `G3` wrong    50,000   ⇒ coef = 50,000 (its window opens last)
    /// Unstake to `S = 200,000`:
    ///   first sub-segment (G3 window not open)  `Lc = 90,000`,  `F = 110,000 ≥ 100,000` → not capped
    ///   second sub-segment (G3 window open)     `Lc = 140,000`, `F =  60,000 <  100,000` → capped
    /// Both regimes occur within the same settlement.
    function _playT3() internal {
        vm.warp(T0 + 80 hours);
        _inject(3_000e18);
        stk.advance(type(uint32).max);

        // ── Period 1: V[1] votes 100,000 correctly ──
        uint256 u1 = T0 + 80 hours;
        _open(1, u1);
        G = uint32(Windows.per(uint256(uint40(u1 - 121 hours)) + Windows.B168, U0));
        _vote(1, 1, 1, 100_000e18);
        _vote(3, 1, 1, 200_000e18); // makes option 1 win
        vm.warp(u1 + DELTA);
        stk.advance(type(uint32).max);
        _reveal(1, 1, 1);
        _reveal(3, 1, 1);

        // ── Period 2 (+5 days): V[1] votes 90,000 wrong ──
        uint256 u2 = u1 + 5 * DELTA;
        vm.warp(u2);
        stk.advance(type(uint32).max);
        _open(2, u2);
        G2 = uint32(Windows.per(uint256(uint40(u2 - 121 hours)) + Windows.B168, U0));
        _vote(1, 2, 2, 90_000e18);
        // option 1 wins, V[1]'s option 2 loses (V[3]'s first vote already used part of its allowance)
        _vote(3, 2, 1, 150_000e18);
        vm.warp(u2 + DELTA);
        stk.advance(type(uint32).max);
        _reveal(1, 2, 2);
        _reveal(3, 2, 1);

        // ── Period 3 (+10 days): V[1] votes another 50,000 wrong ──
        uint256 u3 = u1 + 10 * DELTA;
        vm.warp(u3);
        stk.advance(type(uint32).max);
        _open(3, u3);
        G3 = uint32(Windows.per(uint256(uint40(u3 - 121 hours)) + Windows.B168, U0));
        _vote(1, 3, 2, 50_000e18);
        _vote(3, 3, 1, 100_000e18);
        vm.warp(u3 + DELTA);
        stk.advance(type(uint32).max);
        _reveal(1, 3, 2);
        _reveal(3, 3, 1);

        // ── Classify everything, unstake to 200,000 ──
        vm.warp(u3 + 2 * DELTA);
        stk.advance(type(uint32).max);
        for (uint256 i = 0; i < V.length; ++i) {
            stk.classifyBallots(V[i], type(uint32).max);
        }
        _unstakeTo(1, 200_000e18);
    }

    struct T3 {
        uint256 S;
        uint256 wA;
        uint256 lcEarly;
        uint256 lcLate;
        uint256 bnd3;
        uint256 aPaid0;
        uint256 aMid0;
        uint256 aNow0;
        uint256 dA1;
        uint256 dA2;
        uint256 o0;
        uint256 p0;
        uint256 dOwed;
        uint256 dPool;
        uint256 b1;
        uint256 c1;
        uint256 tw1;
        uint256 b2;
        uint256 c2;
        uint256 tw2;
    }

    /// Preconditions: the shape of the three keys and S after unstaking
    function _t3Premise(T3 memory q) internal view {
        q.wA = _keyOf(V[1], G).W;
        assertEq(q.wA, 100_000e18, "100,000 voted correctly on G");
        assertEq(uint256(_keyOf(V[1], G).c) - q.wA - _keyOf(V[1], G).X, 0, "G all correct, coef 0");
        assertEq(uint256(_keyOf(V[1], G2).c) - _keyOf(V[1], G2).W - _keyOf(V[1], G2).X, 90_000e18, "coef G2");
        assertEq(uint256(_keyOf(V[1], G3).c) - _keyOf(V[1], G3).W - _keyOf(V[1], G3).X, 50_000e18, "coef G3");
        assertTrue(_keyOf(V[1], G).ready && _keyOf(V[1], G2).ready && _keyOf(V[1], G3).ready, "all three keys ready");
        (uint96 stake_,) = stk.xAcct1(V[1]);
        q.S = uint256(stake_);
        assertEq(q.S, 200_000e18, "S");
        q.lcEarly = 90_000e18; // the active set is only G2
        q.lcLate = 140_000e18; // after G3's window opens
        q.bnd3 = Windows.bnd(uint256(G3) + 1, U0);
    }

    /// Expected values per sub-segment, from the formula
    function _t3Expected(T3 memory q) internal view {
        (q.b1, q.c1, q.tw1) = _expBoost(q.S, q.wA, q.lcEarly);
        (q.b2, q.c2, q.tw2) = _expBoost(q.S, q.wA, q.lcLate);
        assertEq(q.b1, 99 * 100_000e18, "sub-segment 1 not capped: F = 110,000 >= W");
        assertEq(q.c1, 0, "sub-segment 1: nothing clipped");
        assertEq(q.b2, 99 * 60_000e18, "sub-segment 2 capped at F = 60,000");
        assertEq(q.c2, 99 * 100_000e18 - 99 * 60_000e18, "sub-segment 2 clipped 99x40,000");
        assertTrue(q.b1 != q.b2, "the sub-segments must differ, otherwise a constant Lc would also pass");
    }

    /// One settlement crosses `G3`'s window start; each sub-segment uses its own `Lc`.
    function test_lc_changes_across_subsegments() public {
        _playT3();

        T3 memory q;
        _t3Premise(q);

        (, uint40 lastAt) = stk.xAcct1(V[1]);
        assertTrue(
            q.bnd3 > uint256(lastAt), "precondition: G3's window start is inside the settled span (past its left end)"
        );

        _inject(5_000e18);
        stk.advance(type(uint32).max);
        vm.warp(q.bnd3 + 3 * DELTA);
        stk.advance(type(uint32).max);
        assertTrue(
            block.timestamp < Windows.bnd(uint256(G) + 1 + M, U0),
            "precondition: G's window has not ended, otherwise _stepEnd has already removed the boost"
        );

        (q.o0,) = stk.xOwed(V[1]);
        (q.p0,) = stk.xPoolOwed(V[1]);
        (q.aPaid0,) = stk.xAPaid(V[1]);
        (q.aMid0,) = stk.xAAt(uint32(Windows.per(q.bnd3, U0)));

        uint256[2] memory aNow = stk.xSync();
        q.aNow0 = aNow[0];
        assertFalse(stk.xSettle(V[1], aNow, uint40(block.timestamp)), "precondition: not held (all three keys ready)");

        {
            (uint256 o1,) = stk.xOwed(V[1]);
            (uint256 p1,) = stk.xPoolOwed(V[1]);
            q.dOwed = o1 - q.o0;
            q.dPool = p1 - q.p0;
        }
        q.dA1 = q.aMid0 - q.aPaid0;
        q.dA2 = q.aNow0 - q.aMid0;
        assertTrue(q.dA1 > 0, "precondition: sub-segment 1 has a real increment, otherwise only half is tested");
        assertTrue(q.dA2 > 0, "precondition: same for sub-segment 2");

        _t3Expected(q);

        assertEq(q.dOwed, q.tw1 * q.dA1 + q.tw2 * q.dA2, "dOwed == Sum_seg totalWeight*dA");
        assertEq(q.dPool, q.c1 * q.dA1 + q.c2 * q.dA2, "dPoolOwed == Sum_seg clipped*dA");

        // Both "constant Lc" variants must differ from the correct value
        assertTrue(q.dOwed != q.tw1 * (q.dA1 + q.dA2), "using sub-segment 1's Lc throughout gives a different result");
        assertTrue(q.dOwed != q.tw2 * (q.dA1 + q.dA2), "using sub-segment 2's Lc throughout gives a different result");
    }

    // ══════════════ Mutually exclusive use of the stake: both paths must cost the same ══════════════
    //
    // Example: stake 150, holding 100 voted correctly (key a) and 50 (key b) at the same time, then losing 100:
    //   the formula gives 99×[min(100,50) + min(50,50)] = 99×100, at most 99×50 per key;
    //   replacing "lose 100" with "unstake to 50" also gives 99×100.
    //
    // This test runs each path once end to end; the results must be equal to the wei.
    //
    // Scaled to reachable allowances: W_a = 80,000, W_b = 40,000, F = 40,000,
    // so Σ boost = 99×(40,000 + 40,000) = 99×80,000,
    // while capping the total gives only 99×min(120,000, 40,000) = 99×40,000, off by 2x.

    /// `viaLoss = true` takes "vote another 80,000 wrong", `false` takes "unstake to 40,000"; both end at F = 40,000
    function _playT5(bool viaLoss) internal {
        vm.warp(T0 + 80 hours);
        _inject(3_000e18);
        stk.advance(type(uint32).max);

        uint256 u1 = T0 + 80 hours;
        _open(1, u1);
        G = uint32(Windows.per(uint256(uint40(u1 - 121 hours)) + Windows.B168, U0));
        _vote(1, 1, 1, 80_000e18); // key a: 80,000 correct (sole voter, so it wins)
        vm.warp(u1 + DELTA);
        stk.advance(type(uint32).max);
        _reveal(1, 1, 1);

        uint256 u2 = u1 + 3 * DELTA;
        vm.warp(u2);
        stk.advance(type(uint32).max);
        _open(2, u2);
        G2 = uint32(Windows.per(uint256(uint40(u2 - 121 hours)) + Windows.B168, U0));
        _vote(1, 2, 1, 40_000e18); // key b: 40,000 correct
        vm.warp(u2 + DELTA);
        stk.advance(type(uint32).max);
        _reveal(1, 2, 1);

        if (viaLoss) {
            uint256 u3 = u1 + 6 * DELTA;
            vm.warp(u3);
            stk.advance(type(uint32).max);
            _open(3, u3);
            G3 = uint32(Windows.per(uint256(uint40(u3 - 121 hours)) + Windows.B168, U0));
            _vote(1, 3, 2, 80_000e18); // loses 80,000
            _vote(3, 3, 1, 150_000e18); // makes option 1 win
            vm.warp(u3 + DELTA);
            stk.advance(type(uint32).max);
            _reveal(1, 3, 2);
            _reveal(3, 3, 1);
        }

        vm.warp(u1 + 9 * DELTA);
        stk.advance(type(uint32).max);
        for (uint256 i = 0; i < V.length; ++i) {
            stk.classifyBallots(V[i], type(uint32).max);
        }

        // both paths end at F = S − Lc = 40,000
        _unstakeTo(1, viaLoss ? 120_000e18 : 40_000e18);
    }

    /// Reads V[1]'s current (Σ boost, totalWeight, number of keys, F)
    function _t5Read() internal returns (uint256 sumBoost, uint256 tw, uint256 nKeys, uint256 f) {
        (BoostKey[] memory ks,,, uint256 t,,) = _pvBoost(V[1]);
        nKeys = ks.length;
        for (uint256 i = 0; i < ks.length; ++i) {
            sumBoost += ks[i].boost;
        }
        tw = t;
        f = t - sumBoost; // totalWeight = (S − Lc) + Σ boost
    }

    /// Group 1: two correctly voted keys held at the same time, then a wrong vote.
    function test_two_keys_then_a_loss() public {
        _playT5(true);
        (uint256 sumBoost, uint256 tw, uint256 n, uint256 f) = _t5Read();

        assertEq(n, 2, "only the two correct keys get a boost (the wrong one has W = 0)");
        assertEq(f, 40_000e18, unicode"F = S − Lc = 120,000 − 80,000");
        assertEq(sumBoost, 99 * 80_000e18, unicode"per key: 99×(min(80k,40k) + min(40k,40k))");
        assertEq(tw, 40_000e18 + 99 * 80_000e18, "totalWeight");

        // Capping the total would give only 99×min(120k, 40k), off by 2x
        assertTrue(sumBoost != 99 * 40_000e18, "differs from capping the total");
    }

    /// Group 2: the same two correct keys, but "unstake to the same F" instead of "vote wrong".
    /// This test pins that both paths cost the same.
    function test_two_keys_then_unstake_is_the_same_price() public {
        _playT5(false);
        (uint256 sumBoost, uint256 tw, uint256 n, uint256 f) = _t5Read();

        assertEq(n, 2, "two correct keys");
        assertEq(f, 40_000e18, unicode"F = S − Lc = 40,000 − 0");
        assertEq(sumBoost, 99 * 80_000e18, "same as group 1, to the wei");
        assertEq(tw, 40_000e18 + 99 * 80_000e18, "totalWeight is the same too");
    }

    /// `I4′(2)` (an unready key has `W_g ≤ stake`) does not hold for a key that is past its lock end and still
    /// unready.
    ///
    /// Two mechanisms:
    /// (1) `unstake(amount, maxClassify)` passes the budget to `_settleAndClassify`, which returns
    ///     `(more, held)`; `StakingPersonal.unstake` only checks `held` and drops `more`, and when the budget
    ///     runs out `_classifyMatured` returns exactly `more`. So an unstake can complete with classification
    ///     only partly done.
    /// (2) `_lockedUpper` only holds an amount for keys with `nowTs < _lockEnd(g)`; past its lock end a key holds
    ///     nothing. Before the lock end it holds `coef = c − X` for an unready key (W is not subtracted), which
    ///     is `≥ W`, so before the lock end the original inequality holds and must not be relaxed.
    function test_unready_key_after_lockend_without_liquidation() public {
        vm.warp(T0 + 80 hours);
        _inject(3_000e18);
        stk.advance(type(uint32).max);
        uint256 u1 = T0 + 80 hours;

        // Two ballots in the same period (two markets), both correct
        _open(1, u1);
        _open(2, u1);
        G = uint32(Windows.per(uint256(uint40(u1 - 121 hours)) + Windows.B168, U0));
        _vote(1, 1, 1, 100_000e18);
        _vote(1, 2, 1, 90_000e18);
        vm.warp(u1 + DELTA);
        stk.advance(type(uint32).max);
        _reveal(1, 1, 1);
        _reveal(1, 2, 1);

        // Move past the lock end, with nobody classifying along the way
        vm.warp(Windows.lockEnd(uint256(G), U0) + DELTA);
        stk.advance(type(uint32).max);

        // Classify only one ballot, then unstake the whole staked amount
        // Read the stake first: an external call in the arguments would consume vm.prank
        uint96 all = uint96(stk.stakeOf(V[1]));
        vm.prank(V[1]);
        stk.unstake(all, 1);

        KeyRaw memory r = _keyOf(V[1], G);
        uint256 st = stk.stakeOf(V[1]);

        assertFalse(r.ready, "key still not ready (only one of the two ballots classified)");
        assertTrue(block.timestamp >= Windows.lockEnd(uint256(G), U0), "past the lock end");
        assertEq(st, 0, "everything unstaked: the locked amount holds nothing for a key past its lock end");
        assertEq(uint256(r.W), 100_000e18, "correct amount of the classified ballot");
        assertEq(uint256(r.c), 190_000e18, "committed amount of both ballots");
        assertTrue(uint256(r.W) > st, unicode"W > stake: the original I4′(2) really fails here");
        assertLe(uint256(r.W), uint256(r.c), "but the weaker W <= c still holds past the lock end");
    }
}
