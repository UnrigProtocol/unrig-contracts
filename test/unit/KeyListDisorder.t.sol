// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, MarketsStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {Outcome} from "../../src/Outcome.sol";
import {Token} from "../../src/Token.sol";
import {Staking} from "../../src/Staking.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {PersonalRaw, KeyRaw} from "../../src/interfaces/UnrigTypes.sol";
import {Windows} from "../../src/lib/Windows.sol";

/// Exposes `_scanStart`, `_lockEnd` and `_per` through views. Adds views only; changes no behavior.
contract StakingScanProbe is Staking {
    constructor(StakingCfg memory c) Staking(c) {}

    function scanStartOf(address u, uint256 t) external view returns (uint32) {
        return _scanStart(u, t);
    }

    function lockEndOf(uint256 g) external view returns (uint256) {
        return _lockEnd(g);
    }

    function perOf(uint256 t) external view returns (uint256) {
        return _per(t);
    }
}

/// When `keyList` is out of order, stopping the scan early must not skip a key that is still locked.
///
/// `_scanStart` walks back from `keyTail` and `break`s at the first key with `g + M + 2 ≤ per(t)`, which
/// assumes `keyList` is sorted by `g`. But `_register` appends to `keyList` in order of first registration,
/// with `g = per(revealEndAt)`, and never sorts it, so it is only roughly ascending.
///
/// `escrowWindow` (`R ∈ (now+24h, now+48h]`) bounds the disorder:
/// Y registered before X ⟹ `R_Y − R_X < 24h` ⟹ with Δ=24h, `g_Y ≤ g_X + 1`.
/// The `+2` margin covers exactly this one period. With a smaller Δ (20h / 22.5h) the disorder can reach 2,
/// the margin is not enough, and a still-locked key is skipped: the amount of an incorrect vote unlocks early
/// while the global `_stepEnd` still re-injects over the full window, so the same dividends are counted twice.
///
/// This test pins the margin itself: change `M + 2` to `M + 1` and it fails
/// (`break` fires at `gEarly`, the still-locked key `gLate` is skipped, and `scanStartOf` returns 2, not 0).
/// It is pinned because Δ=24h and `+2` are coupled.
contract KeyListDisorderTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingScanProbe stk;
    Outcome o;
    SovereignVoting voting;

    address constant V = address(0x901E);
    address constant CREATOR = address(0xC0);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;

    uint256 constant MID_EARLY = 1; // R falls one second before a boundary ⟹ the smaller period key
    uint256 constant MID_LATE = 2; // R falls in the larger period key (one full period later)
    uint40 END_EARLY;
    uint40 END_LATE;
    uint8 constant N = 3;
    bytes32 constant SALT = keccak256("kld");

    uint96 constant AMT_LATE = 7_000e18;
    uint96 constant AMT_EARLY = 4_000e18;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        markets = new MarketsStub();
        unrig = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0 = new ERC20Mock("DAI", "DAI", 18);
        a1 = new ERC20Mock("WETH", "WETH", 18);

        address predicted = _addrOf(address(this), vm.getNonce(address(this)) + 2);
        stk = new StakingScanProbe(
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
        assertEq(address(voting), predicted, "predicted voting");

        // The disorder does not need the two R values a full period apart: `escrowWindow` requires
        // `R_Y − R_X < 24h` (strict), so a full Δ=24h gap is out of range. With that gap the two commit phases
        // would also be back to back and never open at the same time (the end of the earlier [E+120h, E+144h) is
        // the start of the later one), so the later market could never be registered first.
        // What it needs: the two R values on either side of the same period boundary, much less than 24h apart.
        // Take `R_EARLY = U0 + 208Δ − 1` (1 second before the boundary, g = 207), `R_LATE = R_EARLY + 1h` (g = 208).
        // 168h = 7Δ, so `END_EARLY = U0 + 201Δ − 1`, about one day after T0.
        END_EARLY = uint40(U0 + 201 * DELTA - 1);
        END_LATE = uint40(uint256(END_EARLY) + 1 hours);
        markets.setBrief(MID_EARLY, CREATOR, END_EARLY, N, uint40(T0));
        markets.setBrief(MID_LATE, CREATOR, END_LATE, N, uint40(T0));

        unrig.transfer(V, 1_000_000e18);
        vm.prank(V);
        unrig.approve(address(stk), type(uint256).max);
        vm.prank(V);
        stk.stake(500_000e18, 0);

        // A moment when both commit phases are open: the two END values are 1 hour apart, so the phases overlap
        // by 23 hours. Take E_EARLY+121h: inside [120h,144h) for the earlier market and exactly at the
        // start (120h) of the later one's phase. Both R values also satisfy `t+24h < R ≤ t+48h` (47h and 48h ahead).
        vm.warp(uint256(END_EARLY) + 121 hours);
    }

    function _addrOf(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _h(uint256 mid, address v, uint8 opt) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), mid, v, opt, SALT));
    }

    function _commit(uint256 mid, uint8 opt, uint96 amount) internal {
        vm.prank(V);
        voting.commit(mid, _h(mid, V, opt), amount, 0);
    }

    /// Computed in the test, without the implementation's getters
    function _specR(uint40 e) internal pure returns (uint256) {
        return uint256(e) + 168 hours;
    }

    function _specPer(uint256 t) internal view returns (uint256) {
        return (t - U0) / DELTA;
    }

    /// Creates the disorder: registers the market with the larger R first, then the one with the smaller R.
    function _registerOutOfOrder() internal returns (uint256 gLate, uint256 gEarly) {
        _commit(MID_LATE, 0, AMT_LATE); // first: larger g
        _commit(MID_EARLY, 0, AMT_EARLY); // second: smaller g
        gLate = _specPer(_specR(END_LATE));
        gEarly = _specPer(_specR(END_EARLY));
    }

    /// Precondition P1: the disorder really exists; keyList is [larger, smaller], exactly 1 period apart.
    function test_premise_keylist_is_out_of_order_by_exactly_one_period() public {
        (uint256 gLate, uint256 gEarly) = _registerOutOfOrder();
        PersonalRaw memory p = stk.personalRaw(V);
        assertEq(uint256(p.keyTail), 2, "precondition: one key registered per market");
        assertEq(uint256(stk.keyAt(V, 0).g), gLate, "precondition: the first key registered has the larger g");
        assertEq(uint256(stk.keyAt(V, 1).g), gEarly, "precondition: the second key registered has the smaller g");
        assertEq(gLate, gEarly + 1, unicode"precondition: disorder of exactly 1 period (the bound for Δ=24h)");
    }

    /// Pins the `+2` margin: at the moment the larger key is still locked and the smaller key has unlocked,
    /// `_scanStart` must still include both keys (return 0) and must not stop early at the smaller key.
    ///
    /// Take `pt = gLate + M`: the last period in which `gLate` is still locked
    /// (`lockEnd(gLate) = bnd(gLate + 1 + M)`), while `gEarly = gLate − 1` has already unlocked.
    /// Change `M + 2` to `M + 1` and `break` fires at `gEarly`, returning 2, and this test fails.
    function test_scan_start_does_not_stop_early_on_the_smaller_key() public {
        (uint256 gLate, uint256 gEarly) = _registerOutOfOrder();
        uint256 pt = gLate + M;
        uint256 t = U0 + pt * DELTA;

        // Precondition: right now the larger key is still locked and the smaller one has unlocked
        assertTrue(t < stk.lockEndOf(gLate), "precondition: the larger key is still locked");
        assertTrue(t >= stk.lockEndOf(gEarly), "precondition: the smaller key has already unlocked");
        assertEq(stk.perOf(t), pt, "precondition: per(t) is the chosen pt");

        assertEq(
            uint256(stk.scanStartOf(V, t)),
            0,
            "no early stop under disorder: both keys must be in the window (this is what the `M + 2` margin is for)"
        );
    }

    /// Positive control: once both keys have unlocked, `_scanStart` should stop at the tail (return 2).
    /// Without this test, the test above would also pass against an implementation whose scanStart is always 0.
    function test_positive_control_scan_start_does_stop_once_both_unlocked() public {
        (uint256 gLate,) = _registerOutOfOrder();
        uint256 t = U0 + (gLate + M + 2) * DELTA;
        assertTrue(t >= stk.lockEndOf(gLate), "precondition: the larger key has unlocked too");
        assertEq(uint256(stk.scanStartOf(V, t)), 2, "once both keys have expired, the window is empty");
    }
}
