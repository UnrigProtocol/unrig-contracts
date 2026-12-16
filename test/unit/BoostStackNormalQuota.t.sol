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

/// Instead of BoostStack.t.sol's artificial `W == S` setup, this goes through the normal allowance path
/// (W = one tenth of the stake, WP Ch.5, "Voting Eligibility and Allowance") and stacks 3 keys, to find out whether
/// the multiplier is 1 + 99n or 1 + 100n − 1.
///
/// The two candidate models read the same at n == 1 (both give 100·W + (S − W)); only n ≥ 2 tells them apart:
///   Model A (1x stake + 99 per key): tw = S + 99·n·W
///   Model B (1x on the non-voting part + 100 per key on the voting part): tw = (S − W) + 100·n·W = S + (100n − 1)·W
/// n = 2: A gives S + 198W, B gives S + 199W; n = 3: A gives S + 297W, B gives S + 299W.
contract BoostStackNormalQuotaTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address constant V0 = address(0xB0051);
    address constant V1 = address(0xB0052);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 constant S = 1_000_000e18;
    uint256 constant S1 = 3_000_000e18;
    uint256 U0;
    uint256 base;
    bytes32 constant SALT = keccak256("boost-stack-audit");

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

        unrig.transfer(V0, 2 * S);
        unrig.transfer(V1, 2 * S1);
        vm.startPrank(V0);
        unrig.approve(address(stk), type(uint256).max);
        stk.stake(uint96(S), 0);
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
        assertFalse(ok, "previews always revert");
        assertEq(_sel(ret), PreviewQuota.selector, "the revert is PreviewQuota");
        assembly { q := mload(add(ret, 0x24)) }
    }

    function _previewBoost(address u) internal returns (BoostKey[] memory keys, bool held, uint40 stopAt, uint256 tw) {
        (bool ok, bytes memory ret) = address(stk).call(abi.encodeWithSignature("previewBoost(address)", u));
        assertFalse(ok, "previews always revert");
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

    /// One full round: open a market → commit a fixed amount A → reveal → classify once R has passed
    function _round(uint256 mid, uint256 commitAt, uint256 amt) internal {
        vm.warp(commitAt);
        stk.advance(type(uint32).max);
        _openMarket(mid, commitAt);
        uint256 q = _previewQuota(V0, mid);
        assertTrue(q >= amt, "non-degenerate: the allowance covers this commit");
        vm.prank(V0);
        voting.commit(mid, _h(mid, V0, 1), uint96(amt), type(uint32).max);

        vm.warp(commitAt + 24 hours);
        stk.advance(type(uint32).max);
        vm.prank(V0);
        voting.reveal(mid, 1, SALT);

        vm.warp(commitAt + 48 hours); // R = commitAt + 47h, already passed
        stk.advance(type(uint32).max);
        stk.classifyBallots(V0, type(uint32).max);
    }

    // ══════════════════════════════════════════════════════════════

    function test_audit_normal_quota_three_keys() public {
        uint256 A = S / 10; // normal allowance path: one tenth (WP Ch.5, "Voting Eligibility and Allowance")
        vm.warp(base);
        stk.advance(type(uint32).max);
        assertEq(uint256(stk.xCutD()), S + S1, unicode"baseline: with no keys, D == Σ stake");

        _round(1, base + 1 hours, A); // R1 = base+48h  → g1 = 212, window starts at base+72h
        _round(2, base + 49 hours, A); // R2 = base+96h  → g2 = 214, window starts at base+120h
        _round(3, base + 97 hours, A); // R3 = base+144h → g3 = 216, window starts at base+168h

        for (uint256 j = 0; j < 3; ++j) {
            KeyRaw memory r = stk.keyAt(V0, uint32(j));
            assertTrue(r.ready, "precondition: all three are ready");
            assertEq(uint256(r.W), A, "precondition: all three voted correctly with the full amount, W == A");
        }
        assertEq(stk.stakeOf(V0), S, "non-degenerate: the staked amount never changes");

        // ── Readout at base+192h: all three windows contain nowTs ──
        vm.warp(base + 192 hours);
        stk.advance(type(uint32).max);
        uint256 d3 = uint256(stk.xCutD());
        (BoostKey[] memory k3,,, uint256 tw3) = _previewBoost(V0);
        assertEq(k3.length, 3, "non-degenerate: all three boosts are active at once");
        assertTrue(
            k3[0].g != k3[1].g && k3[1].g != k3[2].g && k3[0].g != k3[2].g, "non-degenerate: the keys are distinct"
        );
        for (uint256 j = 0; j < 3; ++j) {
            assertEq(k3[j].clipped, 0, "non-degenerate: not capped");
            assertEq(k3[j].W, A, "non-degenerate: W == A for every key");
            assertTrue(k3[j].endAt > block.timestamp, "non-degenerate: no window has ended yet");
        }

        log("A (= S/10)    ", A);
        log("tw3 (3 keys)  ", tw3);
        log("D3            ", d3);
        log("S + 99*3*A    ", S + 99 * 3 * A);
        log("S + 299*A     ", S + 299 * A);
        log("(tw3 - S)/A   ", (tw3 - S) / A);
        log("(D3-S-S1)/A   ", (d3 - S - S1) / A);

        // Model A vs model B, head to head
        assertEq(tw3, S + 99 * 3 * A, unicode"measured: tw = S + 99·n·W (model A)");
        assertTrue(tw3 != S + 299 * A, unicode"measured: not S + (100n − 1)·W (model B)");
        assertEq(d3 - (S + S1), 99 * 3 * A, unicode"cut.D: the three keys add only 297·W in total");
        assertEq(d3, tw3 + S1, "reconciliation: D == own weight + the control staker's 1x stake");

        // ── Net payout of staking dividends: the weight ratio should be (S + 297A) : S1 ──
        a0.mint(address(stk), 60_000e18);
        stk.inject(address(a0));
        vm.warp(base + 192 hours + 3 days);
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
        assertTrue(got1 > 0, "non-degenerate: the control staker did get paid");
        assertApproxRel(got0 * S1, got1 * (S + 99 * 3 * A), 1, "net payout ratio == (S+297A) : S1 (model A)");
    }

    /// Two keys on the normal allowance: a separate measurement at n == 2 (parameters entirely different from
    /// BoostStack.t.sol's W == S setup)
    function test_audit_normal_quota_two_keys() public {
        uint256 A = S / 10;
        vm.warp(base);
        stk.advance(type(uint32).max);

        _round(1, base + 1 hours, A);
        _round(2, base + 49 hours, A);

        vm.warp(base + 144 hours);
        stk.advance(type(uint32).max);
        uint256 d2 = uint256(stk.xCutD());
        (BoostKey[] memory k2,,, uint256 tw2) = _previewBoost(V0);
        assertEq(k2.length, 2, "non-degenerate: both boosts are active at once");
        assertEq(k2[0].clipped, 0, "non-degenerate: key 1 not capped");
        assertEq(k2[1].clipped, 0, "non-degenerate: key 2 not capped");

        log("tw2           ", tw2);
        log("S + 198*A     ", S + 198 * A);
        log("S + 199*A     ", S + 199 * A);
        log("(tw2 - S)/A   ", (tw2 - S) / A);
        assertEq(tw2, S + 198 * A, unicode"measured: at n = 2, tw = S + 198·W");
        assertTrue(tw2 != S + 199 * A, unicode"measured: not S + 199·W");
        assertEq(d2 - (S + S1), 198 * A, unicode"cut.D: the two keys add only 198·W in total");
    }
}
