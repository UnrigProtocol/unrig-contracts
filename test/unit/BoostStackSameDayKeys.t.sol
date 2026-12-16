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

/// Does not use the "stake 10M, then unstake 9M" trick to push W up to S. Every vote uses the normal
/// allowance (W = S/10), and 3 keys are active at the same time, to see whether boosts stack as
/// 1 + 99n or as 100n.
contract BoostStackSameDayKeysTest is TestBase {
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
    uint256 constant W = 100_000e18; // = S/10, the normal allowance cap
    uint256 constant S1 = 3_000_000e18;
    uint256 U0;
    uint256 base;
    bytes32 constant SALT = keccak256("boost-stack-refute");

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

    /// One market end to end: commit at openAt, reveal at openAt+24h, classify at openAt+48h
    function _round(uint256 mid, uint256 openAt) internal returns (uint256 q) {
        vm.warp(openAt);
        stk.advance(type(uint32).max);
        _openMarket(mid, openAt);
        q = _previewQuota(V0, mid);
        vm.prank(V0);
        voting.commit(mid, _h(mid, V0, 1), uint96(q), type(uint32).max);

        vm.warp(openAt + 24 hours);
        stk.advance(type(uint32).max);
        vm.prank(V0);
        voting.reveal(mid, 1, SALT);

        vm.warp(openAt + 48 hours);
        stk.advance(type(uint32).max);
        stk.classifyBallots(V0, type(uint32).max);
    }

    function test_normal_quota_three_keys() public {
        // Three rounds 48 hours apart → g = 212 / 214 / 216; windows start at bnd(213/215/217)
        uint256 q1 = _round(1, base + 1 hours);
        assertEq(q1, W, "normal allowance is S/10, not inflated through a balance-history gap");
        uint256 q2 = _round(2, base + 49 hours);
        assertEq(q2, W, "second vote is also S/10");
        uint256 q3 = _round(3, base + 97 hours);
        assertEq(q3, W, "third vote is also S/10");

        assertEq(stk.stakeOf(V0), S, "never unstaked");

        // -- Reading at base+145h: key 1 (bnd213) and key 2 (bnd215) windows are open, key 3 (bnd217 = base+168h)
        // is not yet --
        vm.warp(base + 145 hours);
        stk.advance(type(uint32).max);
        uint256 d2 = uint256(stk.xCutD());
        (BoostKey[] memory k2s,,, uint256 tw2) = _previewBoost(V0);
        assertEq(k2s.length, 2, "non-degenerate: exactly two keys active now");
        assertTrue(k2s[0].g != k2s[1].g, "non-degenerate: the two keys are on different days");
        assertEq(k2s[0].W, W, "W1");
        assertEq(k2s[1].W, W, "W2");
        assertEq(k2s[0].clipped, 0, "clip1");
        assertEq(k2s[1].clipped, 0, "clip2");
        log("tw2           ", tw2);
        log("D2            ", d2);

        // -- Reading at base+169h: all three windows contain nowTs --
        vm.warp(base + 169 hours);
        stk.advance(type(uint32).max);
        uint256 d3 = uint256(stk.xCutD());
        (BoostKey[] memory k3s,,, uint256 tw3) = _previewBoost(V0);
        assertEq(k3s.length, 3, "non-degenerate: all three keys active now");
        assertTrue(k3s[0].g != k3s[1].g && k3s[1].g != k3s[2].g, "non-degenerate: each key on a different day");
        assertTrue(
            k3s[0].endAt > block.timestamp && k3s[1].endAt > block.timestamp && k3s[2].endAt > block.timestamp,
            "non-degenerate: none of the three windows has ended yet"
        );
        for (uint256 i = 0; i < 3; ++i) {
            assertEq(k3s[i].W, W, "Wi");
            assertEq(k3s[i].clipped, 0, "clipi");
        }
        log("tw3           ", tw3);
        log("D3            ", d3);
        log("g1            ", uint256(k3s[0].g));
        log("g2            ", uint256(k3s[1].g));
        log("g3            ", uint256(k3s[2].g));

        // ══ Criterion ══
        // "1x + 99n" → tw = S + 99·n·W; "100n" → tw = (S − W) + 100·n·W
        log("S + 99*2*W    ", S + 99 * 2 * W);
        log("S-W + 100*2*W ", S - W + 100 * 2 * W);
        log("S + 99*3*W    ", S + 99 * 3 * W);
        log("S-W + 100*3*W ", S - W + 100 * 3 * W);
        assertEq(tw2, S + 99 * 2 * W, "two keys: 1 + 99 + 99");
        assertEq(tw3, S + 99 * 3 * W, "three keys: 1 + 99 + 99 + 99");
        assertEq(d3, tw3 + S1, "reconciliation: cut.D == V0's weight + control staker's stake");

        // Claimed dividend ratio: V0's weight : control staker's weight = (S + 297·W) : S1
        a0.mint(address(stk), 60_000e18);
        stk.inject(address(a0));
        vm.warp(base + 169 hours + 3 days);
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
        assertTrue(got1 > 0, "non-degenerate: control staker receives a dividend");
        assertApproxRel(got0 * S1, got1 * (S + 99 * 3 * W), 1, "claimed ratio == (S+297W) : S1");
    }

    /// Two correct votes on the same day: both ballots merge into the same key g, their W adds up, and there is
    /// only one boost. This is the degenerate "merged into one key" case; it shows why the test above has to
    /// avoid it.
    function test_same_day_two_wins_merge_into_one_key() public {
        // Both markets have the same endTime → same R → same g
        uint256 openAt = base + 1 hours;
        vm.warp(openAt);
        stk.advance(type(uint32).max);
        _openMarket(1, openAt);
        _openMarket(2, openAt);
        uint256 qa = _previewQuota(V0, 1);
        vm.prank(V0);
        voting.commit(1, _h(1, V0, 1), uint96(qa), type(uint32).max);
        uint256 qb = _previewQuota(V0, 2);
        vm.prank(V0);
        voting.commit(2, _h(2, V0, 1), uint96(qb), type(uint32).max);
        log("qa            ", qa);
        log("qb            ", qb);

        vm.warp(openAt + 24 hours);
        stk.advance(type(uint32).max);
        vm.startPrank(V0);
        voting.reveal(1, 1, SALT);
        voting.reveal(2, 1, SALT);
        vm.stopPrank();

        vm.warp(openAt + 48 hours);
        stk.advance(type(uint32).max);
        stk.classifyBallots(V0, type(uint32).max);

        vm.warp(base + 100 hours);
        stk.advance(type(uint32).max);
        (BoostKey[] memory ks,,, uint256 tw) = _previewBoost(V0);
        assertEq(ks.length, 1, "two ballots on the same day merge into one key");
        log("merged W      ", ks[0].W);
        log("merged boost  ", ks[0].boost);
        log("tw (same day) ", tw);
        assertEq(uint256(ks[0].W), qa + qb, "W is the sum of the two ballots");
        assertEq(tw, S + 99 * (qa + qb), "only one 99x boost");
    }
}
