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
import {BoostKey, KeyRaw, PayOut} from "../../src/interfaces/UnrigTypes.sol";
import {PreviewQuota} from "../../src/interfaces/UnrigErrors.sol";

/// Measures the actual effect of the literal 100 in `StakingPersonal._classifyApply`.
///
/// That line is the only literal 100 in the codebase:
///     if (k1.W > 0 && late) _addOwed(u, 100 * uint256(k1.W), aE, aB[0]);
/// `late = t1 > _bnd(g + 1)`, i.e. classification happens after this key's boost window has started; this file
/// calls that line the late top-up. `_classifyApply` is called per key, so two late keys each get their own
/// `100·W`.
/// The open question: while a key is pending, `_dbSum` deducts its `_coef` (weight at 0x). Is that deduction made
/// per key, or only once?
///   - per key: S − ΣW + Σ100W = S + Σ99W → 1 + 99n, correct
///   - only once: one extra base share → 200
///
/// This test does not infer; it measures. Three readings: (a) `previewBoost.totalWeight`; (b) the `cut.D` increase;
/// (c) the net payout of a real `claimReward`. (c) matters most: `_addOwed` goes straight into `owed`, which the
/// weight readings cannot see at all; only real money shows it.
///
/// Positive control: two identical voters in the same run, with identical commits, reveals, amounts and times;
/// the only difference is when `classifyBallots` is called:
///   - `LATE`: classified after the window has opened (takes the late top-up)
///   - `EARLY`: classified before the window opens (`late == false`, no late top-up)
/// Equal net payouts ⇒ nothing over-credited; `LATE` receives more ⇒ over-credited, by the difference.
///
/// `late` is internal and cannot be read, so the non-degeneracy check proves its defining expression instead:
/// `late = acct1[u].lastAt > bnd(g+1)`; `lastAt` is set to `nowTs` by the `_settle` that runs before
/// classification and is not changed by classification itself, so the `lastAt` read right after the classify call
/// returns is the `t1` that `_classifyApply` used.
contract LateClassifyBoostTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address constant LATE = address(0x1A7E); // classifies late
    address constant EARLY = address(0xEA71); // positive control: identical, but classifies early
    address constant PLAIN = address(0xB1A1); // only stakes, never votes; the denominator

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 constant BIG = 10_000_000e18; // stake of each of the two voters
    uint256 constant S = 1_000_000e18; // stake reduced to in the single-key test = that key's W
    uint256 constant W1 = 1_000_000e18; // two-key test: W of the first ballot
    uint256 constant W2 = 900_000e18; // two-key test: W of the second ballot (all the allowance left; not arbitrary)
    uint256 constant SP = 3_000_000e18; // stake of the denominator
    uint256 constant INJ = 6_000_000e18;
    uint256 U0;
    uint256 base;
    bytes32 constant SALT = keccak256("late-classify");

    // Locals of the two-key test live in storage because that test's stack is full (Stack too deep), not to
    // pass values between tests
    uint32 kg1;
    uint32 kg2;
    uint256 pw1;
    uint256 pw2;
    uint256 dA;
    uint256 dB;
    uint256 dC;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        base = U0 + 210 * DELTA;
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

        unrig.transfer(LATE, 2 * BIG);
        unrig.transfer(EARLY, 2 * BIG);
        unrig.transfer(PLAIN, 2 * SP);
        _stake(LATE, uint96(BIG));
        _stake(EARLY, uint96(BIG));
        _stake(PLAIN, uint96(SP));
    }

    function _stake(address u, uint96 amt) internal {
        vm.startPrank(u);
        unrig.approve(address(stk), type(uint256).max);
        stk.stake(amt, 0);
        vm.stopPrank();
    }

    function _addr(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _sel(bytes memory ret) internal pure returns (bytes4 s) {
        if (ret.length < 4) return bytes4(0);
        assembly { s := mload(add(ret, 0x20)) }
    }

    function _h(uint256 mid, address v, uint8 opt) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), mid, v, opt, SALT));
    }

    function _openMarket(uint256 mid, uint256 nowTs) internal {
        markets.setBrief(mid, CREATOR, uint40(nowTs - 121 hours), 3, uint40(nowTs - 200 hours));
    }

    function _previewQuota(address v, uint256 mid) internal returns (uint256 q) {
        (,,, uint40 st) = markets.brief(mid);
        (bool ok, bytes memory ret) = address(stk)
            .call(abi.encodeWithSignature("previewQuota(address,uint256,uint40,uint32)", v, mid, st, type(uint32).max));
        assertFalse(ok, "preview always reverts");
        assertEq(_sel(ret), PreviewQuota.selector, "the revert is PreviewQuota");
        assembly { q := mload(add(ret, 0x24)) }
    }

    function _previewBoost(address u) internal returns (BoostKey[] memory keys, uint256 tw) {
        (bool ok, bytes memory ret) = address(stk).call(abi.encodeWithSignature("previewBoost(address)", u));
        assertFalse(ok, "preview always reverts");
        bytes memory body;
        assembly {
            body := add(ret, 4)
            mstore(body, sub(mload(ret), 4))
        }
        (keys,,, tw,,) = abi.decode(body, (BoostKey[], bool, uint40, uint256, uint256, uint256));
    }

    function _bnd(uint256 k) internal view returns (uint256) {
        return U0 + k * DELTA;
    }

    function _per(uint256 t) internal view returns (uint256) {
        return (t - U0) / DELTA;
    }

    function _lastAt(address u) internal view returns (uint256) {
        (, uint40 l) = stk.xAcct1(u);
        return uint256(l);
    }

    function _aPaid0(address u) internal view returns (uint256 v) {
        (v,) = stk.xAPaid(u);
    }

    function _owed0(address u) internal view returns (uint256 v) {
        (v,) = stk.xOwed(u);
    }

    /// How many extra tokens this key would pay its owner if the 100 in the late top-up really credited one
    /// extra base share. This is the test's resolving power: it must be > 0, otherwise `gotL == gotE` is a
    /// vacuous assertion.
    function _oneExtraBase(address u, uint32 g, uint256 w) internal view returns (uint256) {
        (uint256 b,) = stk.xAAt(uint32(uint256(g) + 1));
        return (w * (_aPaid0(u) - b)) / 1e18;
    }

    /// Same, without dividing by P: `_addOwed` credits `owed` with this amount times the multiplier
    function _baseRaw(address u, uint32 g, uint256 w) internal view returns (uint256) {
        (uint256 b,) = stk.xAAt(uint32(uint256(g) + 1));
        return w * (_aPaid0(u) - b);
    }

    function _claim(address u) internal returns (uint256) {
        uint256 p = a0.balanceOf(u);
        vm.prank(u);
        stk.claimReward(PayOut(false, false), type(uint32).max);
        return a0.balanceOf(u) - p;
    }

    function _warp(uint256 t) internal {
        vm.warp(t);
        stk.advance(type(uint32).max);
    }

    // ══════════════════════════════════════════════════════════════
    // Baseline: one late key. W == stake, so the answer should be exactly 100x.
    // ══════════════════════════════════════════════════════════════

    function test_one_late_key_is_100x() public {
        // base: reduce both voters to S; the 72-hour lookback still sees BIG, so the allowance can still be the
        // full amount
        _warp(base);
        vm.prank(LATE);
        stk.unstake(uint96(BIG - S), type(uint32).max);
        vm.prank(EARLY);
        stk.unstake(uint96(BIG - S), type(uint32).max);
        assertEq(stk.stakeOf(LATE), S, "precondition: LATE's stake is S");
        assertEq(stk.stakeOf(EARLY), S, "precondition: EARLY's stake is S");
        a0.mint(address(stk), INJ);
        stk.inject(address(a0));
        assertEq(uint256(stk.xCutD()), 2 * S + SP, unicode"precondition: with no keys, cut.D == Σstake");

        // base+1h: both commit the full amount on market 1
        _warp(base + 1 hours);
        _openMarket(1, base + 1 hours);
        assertEq(_previewQuota(LATE, 1), S, "non-degenerate: LATE's allowance is exactly its whole stake");
        assertEq(_previewQuota(EARLY, 1), S, "non-degenerate: EARLY's allowance is exactly its whole stake");
        vm.prank(LATE);
        voting.commit(1, _h(1, LATE, 1), uint96(S), type(uint32).max);
        vm.prank(EARLY);
        voting.commit(1, _h(1, EARLY, 1), uint96(S), type(uint32).max);

        uint32 g1 = uint32(_per(base + 48 hours));
        assertEq(uint256(g1), 212, "precondition: R = base+48h falls in g = 212");
        assertEq(_bnd(uint256(g1) + 1), base + 72 hours, "precondition: window start bnd(213) = base+72h");

        // base+30h: both reveal the same option
        _warp(base + 30 hours);
        vm.prank(LATE);
        voting.reveal(1, 1, SALT);
        vm.prank(EARLY);
        voting.reveal(1, 1, SALT);

        // base+55h: EARLY classifies early (the window has not opened)
        _warp(base + 55 hours);
        stk.classifyBallots(EARLY, type(uint32).max);
        uint256 tEarly = _lastAt(EARLY);
        assertEq(tEarly, base + 55 hours, "non-degenerate: EARLY's t1 at classification is base+55h");
        assertTrue(
            tEarly <= _bnd(uint256(g1) + 1),
            unicode"non-degenerate: EARLY's t1 ≤ bnd(g+1) ⇒ late == false, no late top-up"
        );
        assertTrue(stk.keyAt(EARLY, 0).ready, "non-degenerate: EARLY's key is ready");
        assertEq(stk.keyAt(EARLY, 0).W, S, "non-degenerate: EARLY's W == S");

        // base+140h: LATE classifies late (the window has been open for 68 hours)
        _warp(base + 140 hours);
        // Before classifying, settle both voters' owed to the same moment: the whole pending period is
        // deducted at 0x, so LATE should now be well behind; that is what the late top-up is about to fill in.
        stk.classifyBallots(LATE, 0); // n = 0: settle only, classify nothing
        stk.classifyBallots(EARLY, type(uint32).max);
        assertEq(stk.keyAt(LATE, 0).W, 0, "non-degenerate: the n=0 step really classified nothing");
        uint256 owedBefore = _owed0(LATE);
        uint256 owedRef = _owed0(EARLY);
        assertTrue(owedRef > owedBefore, "non-degenerate: before classifying, LATE is well behind (pending span at 0x)");
        log("1key owed pre ", owedBefore / 1e18);
        log("1key owed ref ", owedRef / 1e18);

        uint256 rawS = _baseRaw(LATE, g1, S);
        stk.classifyBallots(LATE, type(uint32).max);
        log("1key owed post", _owed0(LATE) / 1e18);
        assertEq(_owed0(LATE), owedRef, "non-degenerate: the late top-up ran; LATE now equals EARLY to the wei");
        assertEq(
            _owed0(LATE) - owedBefore,
            100 * rawS,
            unicode"the late top-up credits owed exactly 100·W·ΔA, to the wei (1 base share + 99 boost shares)"
        );
        uint256 tLate = _lastAt(LATE);
        assertEq(tLate, base + 140 hours, "non-degenerate: LATE's t1 at classification is base+140h");
        assertTrue(
            tLate > _bnd(uint256(g1) + 1),
            unicode"non-degenerate: LATE's t1 > bnd(g+1) ⇒ late == true, the late top-up ran"
        );
        assertTrue(stk.keyAt(LATE, 0).ready, "non-degenerate: LATE's key is ready");
        assertEq(stk.keyAt(LATE, 0).W, S, "non-degenerate: LATE's W == S");
        {
            (uint256 ab0,) = stk.xAAt(uint32(uint256(g1) + 1));
            assertTrue(
                _aPaid0(LATE) > ab0,
                unicode"non-degenerate: accumulator increase over the catch-up span > 0, 100·W ≠ 0"
            );
            assertEq(uint256(stk.xPDone()) >= g1 + 1 ? 1 : 0, 1, "non-degenerate: window-start boundary processed");
        }
        uint256 power1 = _oneExtraBase(LATE, g1, S);

        // ── (a) previewBoost ──
        _warp(base + 144 hours);
        (BoostKey[] memory kL, uint256 twL) = _previewBoost(LATE);
        (BoostKey[] memory kE, uint256 twE) = _previewBoost(EARLY);
        assertEq(kL.length, 1, "non-degenerate: LATE has exactly one active boost now");
        assertEq(kE.length, 1, "non-degenerate: EARLY has exactly one active boost now");
        assertEq(kL[0].clipped, 0, "non-degenerate: LATE is not capped");
        assertEq(kE[0].clipped, 0, "non-degenerate: EARLY is not capped");
        assertTrue(kL[0].endAt > block.timestamp, "non-degenerate: the window has not ended");
        log("1key tw LATE  ", twL);
        log("1key tw EARLY ", twE);
        log("1key twL / S  ", twL / S);
        assertEq(twL, 100 * S, unicode"baseline: one late key, totalWeight == 100·S");
        assertEq(twE, 100 * S, unicode"baseline: one early key, totalWeight is also 100·S");

        // ── (b) cut.D ──
        uint256 d = uint256(stk.xCutD());
        log("1key cut.D    ", d);
        assertEq(d, 2 * 100 * S + SP, unicode"cut.D == 100·S for each voter + 1x for the denominator");

        // ── (c) real money ──
        uint256 gotL = _claim(LATE);
        uint256 gotE = _claim(EARLY);
        uint256 gotP = _claim(PLAIN);
        log("1key got LATE ", gotL);
        log("1key got EARLY", gotE);
        log("1key got PLAIN", gotP);
        assertTrue(gotP > 0, "non-degenerate: the denominator really got paid");
        assertTrue(gotE > 0, "non-degenerate: the control really got paid");
        log("1key L - E    ", gotL > gotE ? gotL - gotE : 0);
        log("1key E - L    ", gotE > gotL ? gotE - gotL : 0);
        log("1key power    ", power1);
        assertTrue(
            power1 > 1e18, "non-degenerate: one extra base share would be a sizeable difference this test can detect"
        );
        assertApproxAbs(
            gotL, gotE, 2, unicode"conclusion: LATE and EARLY net payouts equal ⇒ 100·W not over-credited"
        );
    }

    // ══════════════════════════════════════════════════════════════
    // Main case: two keys pending at the same time, both late, each topped up once with 100·W in the same
    // classifyBallots call.
    // Stake BIG = 10·W1; the two keys' W are W1 and W2.
    // Under 1 + 99n the weight = BIG + 99·(W1 + W2) = 198,100,000e18.
    // If the base were deducted only once, there would be one extra W (900,000e18 or 1,000,000e18 more).
    // ══════════════════════════════════════════════════════════════

    function test_two_late_keys_each_add_100W() public {
        _warp(base);
        a0.mint(address(stk), INJ);
        stk.inject(address(a0));
        dA = uint256(stk.xCutD());
        assertEq(dA, 2 * BIG + SP, unicode"precondition: with no keys, cut.D == Σstake");

        // ── base+1h: market 1, W1 each ──
        _warp(base + 1 hours);
        _openMarket(1, base + 1 hours);
        assertEq(_previewQuota(LATE, 1), W1, "non-degenerate: first allowance = hist/10 = W1");
        vm.prank(LATE);
        voting.commit(1, _h(1, LATE, 1), uint96(W1), type(uint32).max);
        vm.prank(EARLY);
        voting.commit(1, _h(1, EARLY, 1), uint96(W1), type(uint32).max);

        // ── base+25h: market 2, W2 each. The first ballot is not classified yet, so the allowance left is
        // (BIG−W1)/10 = W2 ──
        _warp(base + 25 hours);
        _openMarket(2, base + 25 hours);
        assertEq(
            _previewQuota(LATE, 2),
            W2,
            unicode"non-degenerate: second allowance = (BIG−W1)/10 = W2 (the first ballot still uses allowance)"
        );
        vm.prank(LATE);
        voting.commit(2, _h(2, LATE, 1), uint96(W2), type(uint32).max);
        vm.prank(EARLY);
        voting.commit(2, _h(2, EARLY, 1), uint96(W2), type(uint32).max);

        kg1 = uint32(_per(base + 48 hours));
        kg2 = uint32(_per(base + 72 hours));
        assertEq(uint256(kg1), 212, unicode"precondition: R1 = base+48h → kg1 = 212");
        assertEq(uint256(kg2), 213, unicode"precondition: R2 = base+72h → kg2 = 213");
        assertTrue(kg1 != kg2, "non-degenerate: the two ballots fall in different keys, not merged into one");
        assertEq(_bnd(uint256(kg1) + 1), base + 72 hours, "precondition: window 1 start = base+72h");
        assertEq(_bnd(uint256(kg2) + 1), base + 96 hours, "precondition: window 2 start = base+96h");
        assertEq(stk.keyAt(LATE, 0).W, 0, "precondition: nothing classified yet");
        assertEq(stk.keyAt(LATE, 1).W, 0, "precondition: nothing classified yet");

        // ── reveal ──
        _warp(base + 30 hours); // market 1's reveal phase [base+24h, base+48h)
        vm.prank(LATE);
        voting.reveal(1, 1, SALT);
        vm.prank(EARLY);
        voting.reveal(1, 1, SALT);
        _warp(base + 50 hours); // market 2's reveal phase [base+48h, base+72h)
        vm.prank(LATE);
        voting.reveal(2, 1, SALT);
        vm.prank(EARLY);
        voting.reveal(2, 1, SALT);

        // ── control EARLY: both ballots classified before their window starts ──
        _warp(base + 55 hours); // R1 = base+48h has passed; R2 = base+72h has not
        stk.classifyBallots(EARLY, type(uint32).max);
        assertEq(_lastAt(EARLY), base + 55 hours, "non-degenerate: EARLY classifies key 1 at t1 = base+55h");
        assertTrue(base + 55 hours <= _bnd(uint256(kg1) + 1), "non-degenerate: EARLY key 1 late == false");
        assertTrue(stk.keyAt(EARLY, 0).ready, "non-degenerate: EARLY key 1 is ready");
        assertFalse(stk.keyAt(EARLY, 1).ready, "non-degenerate: EARLY key 2 is not ready yet (R2 not reached)");

        _warp(base + 80 hours); // R2 = base+72h has passed; window 2 start base+96h has not
        stk.classifyBallots(EARLY, type(uint32).max);
        assertEq(_lastAt(EARLY), base + 80 hours, "non-degenerate: EARLY classifies key 2 at t1 = base+80h");
        assertTrue(base + 80 hours <= _bnd(uint256(kg2) + 1), "non-degenerate: EARLY key 2 late == false");
        assertTrue(stk.keyAt(EARLY, 1).ready, "non-degenerate: EARLY key 2 is ready");
        assertEq(stk.keyAt(EARLY, 0).W, W1, "non-degenerate: EARLY key 1's W == W1");
        assertEq(stk.keyAt(EARLY, 1).W, W2, "non-degenerate: EARLY key 2's W == W2");

        // The global ledger ignores personal classification: LATE has classified nothing, yet both voters'
        // boosts are already in cut.D, added at the boundary
        dB = uint256(stk.xCutD());
        log("2key D @+80h  ", dB);
        assertEq(dB - dA, 2 * 99 * W1, unicode"cut.D: window 1 open, +99·W1 per voter (regardless of classification)");
        assertEq(stk.keyAt(LATE, 0).W, 0, "non-degenerate: LATE really has classified nothing yet");

        // ── base+140h: LATE classifies both keys late at once; both take the late top-up ──
        _warp(base + 140 hours);
        dC = uint256(stk.xCutD());
        assertEq(dC - dB, 2 * 99 * W2, unicode"cut.D: window 2 also open, another +99·W2 for each voter");
        {
            (uint256 b1,) = stk.xAAt(uint32(uint256(kg1) + 1));
            (uint256 b2,) = stk.xAAt(uint32(uint256(kg2) + 1));
            assertTrue(
                b1 > 0 && b2 > b1, "non-degenerate: accumulator at both window starts is set and strictly increasing"
            );
        }
        // First settle both to the same moment, LATE classifying nothing, to measure what the late top-up will add
        stk.classifyBallots(LATE, 0);
        stk.classifyBallots(EARLY, type(uint32).max);
        assertEq(stk.keyAt(LATE, 0).W, 0, "non-degenerate: the n=0 step really classified nothing");
        assertEq(stk.keyAt(LATE, 1).W, 0, "non-degenerate: the n=0 step really classified nothing");
        uint256 owedBefore = _owed0(LATE);
        uint256 owedRef = _owed0(EARLY);
        assertTrue(
            owedRef > owedBefore,
            "non-degenerate: before classifying, LATE is well behind (both pending periods deducted at 0x)"
        );
        log("2key owed pre ", owedBefore / 1e18);
        log("2key owed ref ", owedRef / 1e18);
        pw1 = _oneExtraBase(LATE, kg1, W1);
        pw2 = _oneExtraBase(LATE, kg2, W2);

        uint256 rawSum = _baseRaw(LATE, kg1, W1) + _baseRaw(LATE, kg2, W2);
        stk.classifyBallots(LATE, type(uint32).max);
        log("2key owed post", _owed0(LATE) / 1e18);
        assertEq(_owed0(LATE), owedRef, unicode"non-degenerate: after both 100·W top-ups, LATE == EARLY to the wei");
        assertEq(
            _owed0(LATE) - owedBefore,
            100 * rawSum,
            unicode"two late keys, one 100·W top-up each: owed is credited exactly 100·(W1·ΔA1 + W2·ΔA2), to the wei"
        );
        uint256 tL = _lastAt(LATE);
        assertEq(tL, base + 140 hours, "non-degenerate: both of LATE's classifications use t1 = base+140h");
        assertTrue(tL > _bnd(uint256(kg1) + 1), "non-degenerate: key 1 late == true");
        assertTrue(tL > _bnd(uint256(kg2) + 1), "non-degenerate: key 2 late == true (both are late)");
        assertTrue(stk.keyAt(LATE, 0).ready && stk.keyAt(LATE, 1).ready, "non-degenerate: both keys are ready");
        assertEq(stk.keyAt(LATE, 0).W, W1, "non-degenerate: LATE key 1's W == W1");
        assertEq(stk.keyAt(LATE, 1).W, W2, "non-degenerate: LATE key 2's W == W2");
        {
            (uint256 b2,) = stk.xAAt(uint32(uint256(kg2) + 1));
            assertTrue(_aPaid0(LATE) > b2, unicode"non-degenerate: key 2's catch-up span is non-empty (100·W2 ≠ 0)");
        }

        // ── (a) previewBoost: both active at once ──
        _warp(base + 144 hours);
        (BoostKey[] memory kL, uint256 twL) = _previewBoost(LATE);
        (BoostKey[] memory kE, uint256 twE) = _previewBoost(EARLY);
        assertEq(kL.length, 2, "non-degenerate: LATE has two boosts active now");
        assertEq(kE.length, 2, "non-degenerate: EARLY has two boosts active now");
        assertTrue(kL[0].startAt != kL[1].startAt, "non-degenerate: the two window starts differ");
        assertTrue(
            kL[0].endAt > block.timestamp && kL[1].endAt > block.timestamp, "non-degenerate: neither window has ended"
        );
        assertEq(kL[0].clipped, 0, "non-degenerate: key 1 clipped == 0");
        assertEq(kL[1].clipped, 0, "non-degenerate: key 2 clipped == 0");
        assertEq(kL[0].W, W1, "non-degenerate: key 1's W == W1");
        assertEq(kL[1].W, W2, "non-degenerate: key 2's W == W2");
        {
            (uint96 aw1, uint96 cp1) = stk.xKeyB(kg1);
            (uint96 aw2, uint96 cp2) = stk.xKeyB(kg2);
            assertEq(uint256(aw1), 2 * W1, "non-degenerate: global ledger addW at kg1 == both voters' W1");
            assertEq(uint256(aw2), 2 * W2, "non-degenerate: global ledger addW at kg2 == both voters' W2");
            assertEq(uint256(cp1), 0, "non-degenerate: kg1 clipped == 0");
            assertEq(uint256(cp2), 0, "non-degenerate: kg2 clipped == 0");
        }
        assertEq(stk.stakeOf(LATE), BIG, "non-degenerate: LATE's stake never changed");
        assertEq(stk.stakeOf(EARLY), BIG, "non-degenerate: EARLY's stake never changed");

        uint256 want = BIG + 99 * (W1 + W2);
        log("2key tw LATE  ", twL);
        log("2key tw EARLY ", twE);
        log("2key want     ", want);
        log("2key tw/W1    ", twL / W1);
        assertEq(twL, want, unicode"(a) totalWeight == stake + 99·(W1+W2), i.e. 1 + 99n");
        assertEq(twE, want, "(a) EARLY reads the same");

        // ── (b) cut.D ──
        dA = uint256(stk.xCutD());
        log("2key cut.D    ", dA);
        assertEq(dA, 2 * want + SP, "(b) cut.D == (1+99n) for each voter + the denominator");

        // ── (c) real money, part 1: realize the whole late/early difference ──
        uint256 gotL = _claim(LATE);
        uint256 gotE = _claim(EARLY);
        uint256 gotP = _claim(PLAIN);
        log("2key got LATE ", gotL);
        log("2key got EARLY", gotE);
        log("2key got PLAIN", gotP);
        assertTrue(gotE > 0 && gotP > 0, "non-degenerate: control and denominator both really got paid");
        log("2key L - E    ", gotL > gotE ? gotL - gotE : 0);
        log("2key E - L    ", gotE > gotL ? gotE - gotL : 0);
        log("2key power k1 ", pw1);
        log("2key power k2 ", pw2);
        assertTrue(
            pw1 > 1e18 && pw2 > 1e18,
            "non-degenerate: one extra base share (on either key) would be a sizeable difference this test can detect"
        );
        assertApproxAbs(
            gotL,
            gotE,
            2,
            unicode"(c) conclusion: both late vs both on time pay the same ⇒ no 100·W top-up over-credits"
        );

        // ── (c) real money, part 2: weights constant throughout; measure the payout ratio ──
        _warp(base + 168 hours);
        uint256 g2L = _claim(LATE);
        uint256 g2E = _claim(EARLY);
        uint256 g2P = _claim(PLAIN);
        log("2key2 got LATE", g2L);
        log("2key2 got PLN ", g2P);
        assertTrue(g2P > 0, "non-degenerate: denominator also paid in the constant-weight span, ratio is not x/0");
        assertApproxAbs(g2L, g2E, 2, "(c) constant-weight span: LATE and EARLY still pay out the same");
        // want : SP == g2L : g2P
        assertApproxRel(g2L * SP, g2P * want, 2, unicode"(c) payout ratio == (stake + 99·(W1+W2)) : stake");
        log("2key2 ratio*1e6", (g2L * 1e6) / g2P);
        log("2key2 want/SP*1e6", (want * 1e6) / SP);
    }
}
