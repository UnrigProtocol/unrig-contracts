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
import {KeyRaw, PayOut} from "../../src/interfaces/UnrigTypes.sol";
import {PreviewQuota} from "../../src/interfaces/UnrigErrors.sol";

/// Measures real money only. Reads neither cut.D nor previewBoost.totalWeight; uses only what claimReward
/// actually pays out plus the released amount from xRel.
/// Two phases: (1) only key 1 is active; (2) both keys are active at once.
contract BoostPayoutReadoutTest is TestBase {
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
    uint256 constant BIG = 10_000_000e18;
    uint256 constant S = 1_000_000e18;
    uint256 constant S1 = 3_000_000e18;
    uint256 U0;
    uint256 base;
    bytes32 constant SALT = keccak256("readout-check");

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
        assertFalse(ok, "previews always revert");
        assertEq(_sel(ret), PreviewQuota.selector, "the revert is PreviewQuota");
        assembly { q := mload(add(ret, 0x24)) }
    }

    /// Both stakers claim once; returns each one's net payout
    function _claimBoth() internal returns (uint256 g0, uint256 g1) {
        uint256 p0 = a0.balanceOf(V0);
        uint256 p1 = a0.balanceOf(V1);
        vm.prank(V0);
        stk.claimReward(PayOut(false, false), type(uint32).max);
        vm.prank(V1);
        stk.claimReward(PayOut(false, false), type(uint32).max);
        g0 = a0.balanceOf(V0) - p0;
        g1 = a0.balanceOf(V1) - p1;
    }

    function _flush() internal {
        stk.classifyBallots(V0, type(uint32).max);
        stk.classifyBallots(V1, type(uint32).max);
    }

    function test_readout_money_only() public {
        vm.warp(base);
        vm.prank(V0);
        stk.unstake(uint96(BIG - S), type(uint32).max);
        stk.advance(type(uint32).max);

        vm.warp(base + 1 hours);
        _openMarket(1, base + 1 hours);
        uint256 q1 = _previewQuota(V0, 1);
        assertEq(q1, S, "allowance is non-degenerate");
        vm.prank(V0);
        voting.commit(1, _h(1, V0, 1), uint96(q1), type(uint32).max);

        vm.warp(base + 25 hours);
        stk.advance(type(uint32).max);
        vm.prank(V0);
        voting.reveal(1, 1, SALT);

        vm.warp(base + 49 hours);
        stk.advance(type(uint32).max);
        stk.classifyBallots(V0, type(uint32).max);
        assertTrue(stk.keyAt(V0, 0).ready, "key 1 ready");
        _openMarket(2, base + 49 hours);
        uint256 q2 = _previewQuota(V0, 2);
        assertEq(q2, S, "allowance is non-degenerate 2");
        vm.prank(V0);
        voting.commit(2, _h(2, V0, 1), uint96(q2), type(uint32).max);

        vm.warp(base + 73 hours);
        stk.advance(type(uint32).max);
        vm.prank(V0);
        voting.reveal(2, 1, SALT);
        // Inject here: the release runs linearly from the next boundary, bnd(214) = base+96h, so all of
        // [96h, 119h] falls within "key 1's window open, key 2's window not yet open".
        a0.mint(address(stk), 60_000e18);
        stk.inject(address(a0));

        vm.warp(base + 97 hours);
        stk.advance(type(uint32).max);
        stk.classifyBallots(V0, type(uint32).max);
        assertTrue(stk.keyAt(V0, 1).ready, "key 2 ready");

        // ── Flush: put both stakers' settlement points at base+97h (release only began at base+96h) ──
        _flush();

        // ══ Phase 1: only key 1 active (window [base+72h, ...]; key 2's opens only at base+120h) ══
        vm.warp(base + 119 hours);
        stk.advance(type(uint32).max);
        uint256 rel0 = stk.xRel(0);
        (uint256 A0, uint256 B0) = _claimBoth();
        log("phase1 V0     ", A0);
        log("phase1 V1     ", B0);
        assertTrue(B0 > 0, "non-degenerate: the control staker got paid");
        // Expected weight ratio = 100·S : S1
        assertApproxRel(A0 * S1, B0 * 100 * S, 1, unicode"phase 1: net payout ratio == 100·S : S1");
        log("phase1 x3/g1  ", (A0 * 3) / B0); // expect 100
        log("phase1 ratio6 ", (A0 * S1 * 1e6) / (B0 * S)); // expect 100000000

        // ── base+120h: key 2's window opens; both claim once first to pin their settlement points at the boundary ──
        vm.warp(base + 120 hours);
        stk.advance(type(uint32).max);
        // This must be a claim, not just a settlement: in the short [119h, 120h] stretch only key 1 is active (100x).
        // With only _flush it would stay in owed, be paid out with phase 2, and pull the ratio below 199.
        (uint256 mA, uint256 mB) = _claimBoth();
        log("bridge V0     ", mA);
        log("bridge V1     ", mB);

        // ══ Phase 2: both keys active ══
        vm.warp(base + 144 hours + 3 days);
        stk.advance(type(uint32).max);
        uint256 rel1 = stk.xRel(0);
        (uint256 A1, uint256 B1) = _claimBoth();
        log("phase2 V0     ", A1);
        log("phase2 V1     ", B1);
        assertTrue(B1 > 0, "non-degenerate: the control staker got paid");
        assertApproxRel(A1 * S1, B1 * 199 * S, 1, unicode"phase 2: net payout ratio == 199·S : S1");
        log("phase2 x3/g1  ", (A1 * 3) / B1); // expect 199
        log("phase2 ratio6 ", (A1 * S1 * 1e6) / (B1 * S)); // expect 199000000

        // Negative check: 200x would fail
        uint256 d200 = A1 * S1 > B1 * 200 * S ? A1 * S1 - B1 * 200 * S : B1 * 200 * S - A1 * S1;
        assertTrue(d200 * 1e6 > 1 * (B1 * 200 * S), "negative check: the net payout ratio is clearly not 200x");

        // ══ Conservation: the two stakers' claims add up to what this segment released (up to division remainders) ══
        uint256 rel = rel1 - rel0;
        log("released seg  ", rel);
        log("claimed sum   ", A1 + B1);
        // rel0 was measured at 119h, so this segment also covers the "bridge" claims at 120h
        uint256 sum = A1 + B1 + mA + mB;
        log("claimed+bridge", sum);
        assertTrue(sum <= rel, "conservation: claimed does not exceed released");
        assertApproxRel(
            sum, rel, 10, "conservation: claimed ~= released (global denominator D and personal cr on the same basis)"
        );
    }
}
