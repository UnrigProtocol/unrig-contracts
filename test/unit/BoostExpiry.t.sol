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
import {BoostKey, KeyRaw} from "../../src/interfaces/UnrigTypes.sol";
import {PreviewQuota} from "../../src/interfaces/UnrigErrors.sol";

/// Once a boost expires, does its 99x come back out of `cut.D`? (I1)
///
/// ===== Why this test exists =====
///
/// The boost side of I1 (`cut.D == Σstake + Σghosts not yet removed + 99·Σ(addW − clipped)`) is checked
/// addition by addition in `BoostStack.t.sol::test_boost_stack_two_keys_is_199x_not_200x`:
/// `d1 − d0 == 99·S`, `d2 − d0 == 198·S`.
///
/// But each of the three BoostStack files asserts "the window has not ended yet" (`endAt > block.timestamp`)
/// as a precondition: the tests are built to stop before any key expires. How a boost goes into D is checked
/// step by step; whether 99·W comes back out after the key expires is not checked by any test.
///
/// What could go wrong on the removal side:
///   · `99` → `98` on removal: each key leaves 1x behind, D only ever grows, and every staker's dividend is
///     diluted by expired ghost weight
///   · `started == 0` → `!= 0`: a boost that has taken effect is never removed
///   · `started` never set: the end branch always returns early; boosts are never removed and penalties are
///     never re-injected
///
/// ===== Timeline (same setup as `BoostStack.t.sol`, one key only, then run past the window) =====
///   base = U0 + 210·DELTA
///   base+0h    V0 unstakes down to S (the historical checkpoint is still BIG, so the allowance is the full S)
///   base+1h    commit the full S on market 1   → R₁ = base+48h → g₁ = 212
///   base+25h   reveal (option 1)
///   base+49h   classify → key 1 ready, W == S
///   base+72h   = bnd(213): window starts
///   base+100h  reading "added": D == Σstake + 99·S (the baseline)
///   bnd(243)   window ends
///   after      reading "removed": D must be back to Σstake ← the pinning assertion
contract BoostExpiryTest is TestBase {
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
    uint256 constant BIG = 10_000_000e18;
    uint256 constant S = 1_000_000e18;
    uint256 constant S1 = 3_000_000e18;
    uint256 U0;
    uint256 base;
    bytes32 constant SALT = keccak256("boost-expiry");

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
        assembly {
            s := mload(add(ret, 0x20))
        }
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
        assembly {
            q := mload(add(ret, 0x24))
        }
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

    function _drain() internal {
        for (uint256 i = 0; i < 128; ++i) {
            if (stk.advance(type(uint32).max) == 0) return;
        }
        revert("advance did not finish");
    }

    /// Runs to the moment key 1 becomes ready and returns its key index g₁
    function _oneKeyReady() internal returns (uint32 g1) {
        vm.warp(base);
        vm.prank(V0);
        stk.unstake(uint96(BIG - S), type(uint32).max);
        assertEq(stk.stakeOf(V0), S, "precondition: the staked amount is now S");
        _drain();
        assertEq(uint256(stk.xCutD()), S + S1, unicode"precondition: with no keys, cut.D == Σstake");

        vm.warp(base + 1 hours);
        _openMarket(1, base + 1 hours);
        uint256 q1 = _previewQuota(V0, 1);
        assertEq(q1, S, "non-degenerate: the allowance is exactly the whole stake (W must equal S)");
        vm.prank(V0);
        voting.commit(1, _h(1, V0, 1), uint96(q1), type(uint32).max);

        vm.warp(base + 25 hours);
        _drain();
        vm.prank(V0);
        voting.reveal(1, 1, SALT);

        vm.warp(base + 49 hours);
        _drain();
        stk.classifyBallots(V0, type(uint32).max);
        KeyRaw memory r0 = stk.keyAt(V0, 0);
        assertTrue(r0.ready, "precondition: key 1 is ready");
        assertEq(r0.W, S, "precondition: full amount voted correctly, W == S");
        g1 = r0.g;
    }

    /// Runs to the moment both keys are ready and returns (g1, g2).
    /// Same timeline as `BoostStack.t.sol`: the second commit comes after the first ballot has been classified
    /// (for a ready key that voted correctly, `_lockedQ` adds `c − X − W = 0`, so `used` drops to zero)
    /// and is still inside the same 72-hour lookback window, so the second commit also gets the full S.
    function _twoKeysReady() internal returns (uint32 g1, uint32 g2) {
        g1 = _oneKeyReady(); // stops at base+49h, right after key 1 is classified

        _openMarket(2, base + 49 hours);
        uint256 q2 = _previewQuota(V0, 2);
        assertEq(q2, S, "non-degenerate: the second allowance is also the whole stake (same allowance used again)");
        vm.prank(V0);
        voting.commit(2, _h(2, V0, 1), uint96(q2), type(uint32).max);

        vm.warp(base + 73 hours);
        _drain();
        vm.prank(V0);
        voting.reveal(2, 1, SALT);

        vm.warp(base + 97 hours);
        _drain();
        stk.classifyBallots(V0, type(uint32).max);
        KeyRaw memory r1 = stk.keyAt(V0, 1);
        assertTrue(r1.ready, "precondition: key 2 is ready");
        assertEq(uint256(r1.W), S, "precondition: key 2 also voted correctly with the full amount, W == S");
        g2 = r1.g;
        assertTrue(g2 != g1, "non-degenerate: the two keys sit on different day boundaries, not merged into one");
    }

    // ==============================================================

    /// The last half-sentence of WP Ch.5, "Rewards and Lock Penalties": boosts stack, each counts down
    /// its own 30 days, the one that expires first fades first, and the other stays in effect until it ends.
    ///
    /// `BoostStack.t.sol` sets up two staggered keys but never goes past either one's end
    /// (see its `endAt > block.timestamp` preconditions); the other tests in this file use a single key.
    ///
    /// The two keys' ends are 2 days apart (`bnd(g1+1+M)` and `bnd(g2+1+M)`); we read once in between.
    function test_staggered_expiry_first_melts_while_the_second_keeps_running() public {
        (uint32 g1, uint32 g2) = _twoKeysReady();
        uint256 end1 = _bnd(uint256(g1) + 1 + M);
        uint256 end2 = _bnd(uint256(g2) + 1 + M);
        assertTrue(end2 > end1, "precondition: the two ends are staggered");
        assertEq(end2 - end1, (uint256(g2) - g1) * DELTA, "precondition: the stagger = the key index difference");

        // -- (1) both boosts in effect --
        vm.warp(base + 144 hours);
        _drain();
        (BoostKey[] memory k2,,, uint256 tw2) = _previewBoost(V0);
        assertEq(k2.length, 2, "non-degenerate: both boosts are in effect at this moment");
        assertEq(uint256(stk.xCutD()), S + S1 + 198 * S, unicode"both in effect: D == Σstake + 198·S");
        assertEq(tw2, 199 * S, "both in effect: own weight is 199x (not 200x)");

        // -- (2) the one that expires first fades; the other stays in effect --
        vm.warp(end1 + DELTA); // between end1 and end2
        assertTrue(block.timestamp < end2, "precondition: now is between the two ends");
        _drain();
        (BoostKey[] memory k1s,,, uint256 tw1) = _previewBoost(V0);
        assertEq(k1s.length, 1, "pin: only one boost is still in effect (the first to expire has faded)");
        assertEq(uint256(k1s[0].g), uint256(g2), "pin: the remaining boost is key 2, which expires later, not key 1");
        assertEq(uint256(stk.xCutD()), S + S1 + 99 * S, unicode"pin: D drops by only one 99·S");
        assertEq(tw1, 100 * S, "own weight is back to 100x (one boost left)");

        // -- (3) the second boost ends --
        vm.warp(end2 + DELTA);
        _drain();
        (BoostKey[] memory k0,,, uint256 tw0) = _previewBoost(V0);
        assertEq(k0.length, 0, "both boosts have ended");
        assertEq(uint256(stk.xCutD()), S + S1, unicode"D is back to Σstake");
        assertEq(tw0, S, "own weight is back to 1x");
    }

    /// Pinning test: once the boost window is over, 99·W must come fully out of `cut.D` and D is back to Σstake.
    ///
    /// · `99`→`98` on removal: D keeps an extra `1·S`
    /// · boost never removed: D keeps an extra `99·S`
    function test_boost_is_removed_from_D_after_the_window_ends() public {
        uint32 g1 = _oneKeyReady();

        // -- baseline: inside the window, D really did gain 99·S --
        vm.warp(base + 100 hours);
        _drain();
        (BoostKey[] memory kIn,,, uint256 twIn) = _previewBoost(V0);
        assertEq(kIn.length, 1, "non-degenerate: one boost is in effect at this moment");
        assertEq(uint256(kIn[0].clipped), 0, "non-degenerate: this boost is not clipped by the cap");
        assertTrue(kIn[0].endAt > block.timestamp, "baseline is taken inside the window");
        assertEq(uint256(stk.xCutD()), S + S1 + 99 * S, unicode"baseline: inside the window D == Σstake + 99·S");
        assertEq(twIn, 100 * S, "baseline: inside the window own weight is 100x");

        // -- pin: after the window ends, it comes back out --
        uint256 endAt = _bnd(uint256(g1) + 1 + M);
        assertTrue(endAt > block.timestamp, "precondition: the window end has not been reached yet");
        vm.warp(endAt + DELTA);
        _drain();

        (BoostKey[] memory kOut,,, uint256 twOut) = _previewBoost(V0);
        assertEq(kOut.length, 0, "window is over, no key still in effect");
        assertEq(twOut, S, "own weight is back to 1x the stake");
        assertEq(
            uint256(stk.xCutD()),
            S + S1,
            unicode"pin: after the boost expires 99·W is fully removed and cut.D is back to Σstake (I1)"
        );
    }

    /// The window's right end is open: at the end timestamp itself the key is already out.
    ///
    /// The tests above read at `end + 1 day`; this one reads exactly at the end timestamp.
    /// It catches loosening the right-end check in `_boostKeys`, `nowTs >= bnd(g+1+M)`, to `>`
    /// (an off-by-one that keeps the key in effect on its end day).
    ///
    /// The harm is not a wrong amount (`previewBoost` is display only and feeds no amount; see
    /// `StakingPersonal._boostKeys`) but a display that disagrees with the books: on the `cut.D` side,
    /// `_stepEnd` has already removed 99·W at this boundary, while the preview still tells the user "you are at
    /// 100x right now". A user estimating the period's dividend from it would get 100x the real figure.
    function test_the_window_right_end_is_open_key_is_already_out_at_endAt() public {
        uint32 g1 = _oneKeyReady();
        uint256 endAt = _bnd(uint256(g1) + 1 + M);

        // Baseline one day before the end, to show the key is still in effect then (non-degenerate)
        vm.warp(endAt - DELTA);
        _drain();
        (BoostKey[] memory kIn,,, uint256 twIn) = _previewBoost(V0);
        assertEq(kIn.length, 1, "baseline: one day before the end, the key is still in effect");
        assertEq(twIn, 100 * S, "baseline: still 100x at that moment");

        // Exactly at the end timestamp
        vm.warp(endAt);
        _drain();
        assertEq(block.timestamp, endAt, "precondition: now is exactly bnd(g+1+M), not after it");
        (BoostKey[] memory kAt,,, uint256 twAt) = _previewBoost(V0);
        assertEq(kAt.length, 0, "pin: the window's right end is open; the key is already out on its end day");
        assertEq(twAt, S, "pin: own weight is back to 1x on that same day");
        assertEq(
            uint256(stk.xCutD()),
            S + S1,
            unicode"pin: cut.D is also back to Σstake at this moment (display matches the books)"
        );
    }

    /// Removal happens exactly once: however many more times we advance after the window, D does not change
    /// (guards against a double removal, which would underflow and revert, or take it out of others' stake)
    function test_removal_happens_exactly_once() public {
        uint32 g1 = _oneKeyReady();
        vm.warp(_bnd(uint256(g1) + 1 + M) + DELTA);
        _drain();
        uint256 d1 = uint256(stk.xCutD());
        assertEq(d1, S + S1, "precondition: already fully removed");

        vm.warp(block.timestamp + 10 * DELTA);
        _drain();
        assertEq(uint256(stk.xCutD()), d1, "ten more days later D has not changed (removal happens exactly once)");
    }
}
