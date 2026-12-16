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

/// The actual multiplier when two vote boosts stack: a measurement test.
///
/// WP Ch.5, "Rewards and Lock Penalties": the allowance a voter used in a vote they got right earns 100x staking
/// dividend weight for 30 days, and the same allowance voting correctly in two markets stacks two independent
/// boosts, each with its own 30-day countdown.
///
/// This test infers nothing; it measures. The same voter, with the same 1,000,000e18 stake, votes correctly in two
/// markets in turn. The two boost keys land on different day boundaries (g₁ = per(R₁), g₂ = per(R₂), R = E + 168h),
/// both have `W` exactly equal to the voter's staked amount `S` (see below for how), and at a moment when both
/// windows contain nowTs the weight is read in two independent ways:
///   (a) `cut.D` (the pool-wide weight denominator) with 0 / 1 / 2 keys active;
///   (b) `previewBoost.totalWeight` (the voter's share of each unit of accumulator increase at this moment).
///
/// ----- How `W == S` is reached (not just set up by hand) -----
/// `StakingPersonal._quota` gives `q = min((hist − used)/10, stake − used)`, where `hist` is the
/// stake checkpoint 72 hours before the commit. So V0 stakes 10,000,000e18 at T0 and at `base` unstakes
/// 9,000,000e18, keeping 1,000,000e18. Commits within the next 72 hours still get a tenth of 10,000,000e18 as
/// allowance, i.e. 1,000,000e18 = the whole current stake.
/// The second commit comes after the first ballot is classified (for a ready, correct key `_lockedQ` adds
/// `c − X − W = 0`, so `used` drops back to 0) and is still inside that 72-hour lookback, so it also gets the full
/// 1,000,000e18.
///
/// ----- Timeline (base = U0 + 210·DELTA; all times are offsets from a day boundary) -----
///   base+0h    V0 unstakes 9M, keeping S = 1M (no keys exist yet, so nothing gets clipped)
///   base+1h    commit 1M in market 1     → R₁ = base+48h → g₁ = 212
///   base+25h   reveal in market 1 (option 1)
///   base+49h   classify key 1 (R₁ has passed); at the same moment commit 1M in market 2 → R₂ = base+96h → g₂ = 214
///   base+60h   reading 0: neither window has opened
///   base+72h   boundary bnd(213): key 1's boost window opens
///   base+73h   reveal in market 2 (option 1)
///   base+97h   classify key 2 (R₂ has passed)
///   base+100h  reading 1: only key 1's window contains nowTs
///   base+120h  boundary bnd(215): key 2's boost window opens
///   base+144h  reading 2: both windows contain nowTs
contract BoostStackTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address constant V0 = address(0xB0051); // the voter
    address constant V1 = address(0xB0052); // control: stakes, never votes

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 constant BIG = 10_000_000e18; // historical stake (only there to lift the allowance to the full amount)
    uint256 constant S = 1_000_000e18; // staked amount at vote time
    uint256 constant S1 = 3_000_000e18; // control's staked amount (deliberately not a round multiple)
    uint256 U0;
    uint256 base;
    bytes32 constant SALT = keccak256("boost-stack");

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

        unrig.transfer(V0, 2 * BIG);
        unrig.transfer(V1, 2 * S1);
        vm.startPrank(V0);
        unrig.approve(address(stk), type(uint256).max);
        stk.stake(uint96(BIG), 0);
        vm.stopPrank();
        vm.startPrank(V1);
        unrig.approve(address(stk), type(uint256).max);
        stk.stake(uint96(S1), 0);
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
        assertEq(_sel(ret), PreviewQuota.selector, "reverts with PreviewQuota");
        assembly { q := mload(add(ret, 0x24)) }
    }

    function _previewBoost(address u) internal returns (BoostKey[] memory keys, bool held, uint40 stopAt, uint256 tw) {
        (bool ok, bytes memory ret) = address(stk).call(abi.encodeWithSignature("previewBoost(address)", u));
        assertFalse(ok, "preview always reverts");
        bytes memory body;
        assembly {
            body := add(ret, 4)
            mstore(body, sub(mload(ret), 4))
        }
        (keys, held, stopAt, tw,,) = abi.decode(body, (BoostKey[], bool, uint40, uint256, uint256, uint256));
    }

    function _bnd(uint256 k) internal view returns (uint256) {
        return U0 + k * DELTA;
    }

    function _per(uint256 t) internal view returns (uint256) {
        return (t - U0) / DELTA;
    }

    // ══════════════════════════════════════════════════════════════

    function test_boost_stack_two_keys_is_199x_not_200x() public {
        // ── base+0h: cut the stake down to S; the historical checkpoint is still BIG ──
        vm.warp(base);
        vm.prank(V0);
        stk.unstake(uint96(BIG - S), type(uint32).max);
        assertEq(stk.stakeOf(V0), S, "precondition: current staked amount is S");
        stk.advance(type(uint32).max);
        assertEq(uint256(stk.xCutD()), S + S1, unicode"precondition: with no keys, cut.D == Σ stake");

        // ── base+1h: commit the full amount in market 1 ──
        vm.warp(base + 1 hours);
        _openMarket(1, base + 1 hours);
        uint256 q1 = _previewQuota(V0, 1);
        assertEq(q1, S, "non-degenerate: first allowance is exactly the whole stake (W must equal S)");
        vm.prank(V0);
        voting.commit(1, _h(1, V0, 1), uint96(q1), type(uint32).max);

        // ── base+25h: reveal ──
        vm.warp(base + 25 hours);
        stk.advance(type(uint32).max);
        vm.prank(V0);
        voting.reveal(1, 1, SALT);

        // ── base+49h: classify key 1, and commit in market 2 at the same moment ──
        vm.warp(base + 49 hours);
        stk.advance(type(uint32).max);
        stk.classifyBallots(V0, type(uint32).max);
        KeyRaw memory r0 = stk.keyAt(V0, 0);
        assertTrue(r0.ready, "precondition: key 1 is ready");
        assertEq(r0.W, S, "precondition: key 1 voted correctly with the full amount, W == S");

        _openMarket(2, base + 49 hours);
        uint256 q2 = _previewQuota(V0, 2);
        assertEq(q2, S, "non-degenerate: second allowance is also the whole stake (same allowance votes again)");
        vm.prank(V0);
        voting.commit(2, _h(2, V0, 1), uint96(q2), type(uint32).max);

        // ── Reading 0: base+60h, neither window is open ──
        vm.warp(base + 60 hours);
        stk.advance(type(uint32).max);
        uint256 d0 = uint256(stk.xCutD());
        (BoostKey[] memory k0,,, uint256 tw0) = _previewBoost(V0);
        assertEq(k0.length, 0, "precondition: no key's window contains nowTs yet");
        log("D0 (no key)   ", d0);
        log("tw0 (no key)  ", tw0);
        assertEq(tw0, S, "baseline: with no boost, totalWeight is the staked amount itself (1x)");
        assertEq(d0, S + S1, unicode"baseline: with no boost, cut.D is Σ stake");

        // ── base+73h: reveal in market 2 (key 1's window opened at base+72h) ──
        vm.warp(base + 73 hours);
        stk.advance(type(uint32).max);
        vm.prank(V0);
        voting.reveal(2, 1, SALT);

        // ── base+97h: classify key 2 ──
        vm.warp(base + 97 hours);
        stk.advance(type(uint32).max);
        stk.classifyBallots(V0, type(uint32).max);
        KeyRaw memory r1 = stk.keyAt(V0, 1);
        assertTrue(r1.ready, "precondition: key 2 is ready");
        assertEq(r1.W, S, "precondition: key 2 also voted correctly with the full amount, W == S");

        // ── Reading 1: base+100h, only key 1's window contains nowTs ──
        vm.warp(base + 100 hours);
        stk.advance(type(uint32).max);
        uint256 d1 = uint256(stk.xCutD());
        (BoostKey[] memory k1s,,, uint256 tw1) = _previewBoost(V0);
        assertEq(k1s.length, 1, "non-degenerate: exactly one boost is active at this moment");
        assertEq(k1s[0].clipped, 0, "non-degenerate: this boost is not clipped by the cap");
        log("D1 (1 key)    ", d1);
        log("tw1 (1 key)   ", tw1);

        // ── Reading 2: base+144h, both windows contain nowTs ──
        vm.warp(base + 144 hours);
        stk.advance(type(uint32).max);
        uint256 d2 = uint256(stk.xCutD());
        (BoostKey[] memory k2s,,, uint256 tw2) = _previewBoost(V0);

        // ====== Non-degeneracy: both keys are really active at once, and they are distinct ======
        assertEq(k2s.length, 2, "non-degenerate: two boosts are active at once");
        uint32 g1 = k2s[0].g;
        uint32 g2 = k2s[1].g;
        assertTrue(g1 != g2, "non-degenerate: the two keys sit on different day boundaries, not merged into one");
        assertTrue(k2s[0].startAt != k2s[1].startAt, "non-degenerate: the two window starts differ");
        assertEq(uint256(k2s[0].startAt), _bnd(uint256(g1) + 1), "window start = bnd(g+1)");
        assertEq(uint256(k2s[1].startAt), _bnd(uint256(g2) + 1), "window start = bnd(g+1)");
        assertTrue(k2s[0].endAt > block.timestamp, "non-degenerate: key 1's window has not ended");
        assertTrue(k2s[1].endAt > block.timestamp, "non-degenerate: key 2's window has not ended");
        assertTrue(stk.keyAt(V0, 0).ready && stk.keyAt(V0, 1).ready, "non-degenerate: both keys are ready");
        assertEq(k2s[0].W, S, "non-degenerate: key 1's W == S");
        assertEq(k2s[1].W, S, "non-degenerate: key 2's W == S");
        assertEq(k2s[0].clipped, 0, "non-degenerate: key 1 not clipped by the cap");
        assertEq(k2s[1].clipped, 0, "non-degenerate: key 2 not clipped by the cap");
        {
            (uint96 addW1, uint96 clip1) = stk.xKeyB(g1);
            (uint96 addW2, uint96 clip2) = stk.xKeyB(g2);
            log("keyB g1 addW  ", uint256(addW1));
            log("keyB g1 clip  ", uint256(clip1));
            log("keyB g2 addW  ", uint256(addW2));
            log("keyB g2 clip  ", uint256(clip2));
            assertEq(uint256(addW1), S, "non-degenerate: key 1's addW in the global ledger == S");
            assertEq(uint256(addW2), S, "non-degenerate: key 2's addW in the global ledger == S");
            assertEq(uint256(clip1), 0, "non-degenerate: key 1's clipped == 0");
            assertEq(uint256(clip2), 0, "non-degenerate: key 2's clipped == 0");
        }
        assertEq(stk.stakeOf(V0), S, "non-degenerate: staked amount unchanged throughout");
        assertEq(stk.stakeOf(V1), S1, "non-degenerate: control's staked amount unchanged");

        // ====== Result: both independent readings give 199 ======
        log("D2 (2 keys)   ", d2);
        log("tw2 (2 keys)  ", tw2);
        log("boost g1      ", k2s[0].boost);
        log("boost g2      ", k2s[1].boost);
        log("tw1 / S       ", tw1 / S);
        log("tw2 / S       ", tw2 / S);
        log("(D1 - D0)/S   ", (d1 - d0) / S);
        log("(D2 - D0)/S   ", (d2 - d0) / S);

        // (b) previewBoost.totalWeight
        assertEq(tw1, 100 * S, "baseline: with one boost, the allowance's weight is 100x the base stake");
        assertEq(tw2, 199 * S, "result: with two boosts it is 199x (1 + 99 + 99), not 200x");
        assertTrue(tw2 != 200 * S, "result: not 200x");

        // (a) cut.D: each key adds only 99·W to the denominator, not 100·W
        assertEq(d1 - d0, 99 * S, unicode"cut.D: the first key adds only 99·W");
        assertEq(d2 - d0, 198 * S, unicode"cut.D: the two keys add 198·W in total");
        assertEq(d2, tw2 + S1, unicode"reconcile: cut.D == voter's 199·S + control's 1x stake");

        // The voter's share of the total weight at this moment
        log("g1            ", uint256(g1));
        log("g2            ", uint256(g2));
        log("tw2 * 1e6 / D2", (tw2 * 1e6) / d2);

        // ====== Third reading (c): inject a real release and compare what the two stakers actually claim ======
        // V0 and V1 are the only stakers, so by the readings above the weight ratio is 199·S : S1 = 199 : 3.
        a0.mint(address(stk), 60_000e18);
        stk.inject(address(a0));
        vm.warp(base + 144 hours + 3 days); // still well inside both windows
        stk.advance(type(uint32).max);

        uint256 p0 = a0.balanceOf(V0);
        uint256 p1 = a0.balanceOf(V1);
        vm.prank(V0);
        stk.claimReward(PayOut(false, false), type(uint32).max);
        vm.prank(V1);
        stk.claimReward(PayOut(false, false), type(uint32).max);
        uint256 got0 = a0.balanceOf(V0) - p0;
        uint256 got1 = a0.balanceOf(V1) - p1;
        log("V0 claimed    ", got0);
        log("V1 claimed    ", got1);
        assertTrue(got1 > 0, "non-degenerate: the control did receive a payout, so the ratio is not x/0");
        // got0 / got1 should equal 199·S / S1; compare cross-multiplied to avoid losing precision to integer division
        assertApproxRel(got0 * S1, got1 * 199 * S, 1, unicode"claimed dividend ratio == 199·S : S1");
        log("got0*3/got1   ", (got0 * 3) / got1); // expect 199
    }
}
