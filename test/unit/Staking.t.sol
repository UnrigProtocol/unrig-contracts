// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, MarketsStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {Staking} from "../../src/Staking.sol";
import {IStaking} from "../../src/interfaces/IStaking.sol";
import {Outcome} from "../../src/Outcome.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {PayOut} from "../../src/interfaces/UnrigTypes.sol";
import {Windows} from "../../src/lib/Windows.sol";

/// Functional tests for the personal staking ledger.
///
/// These tests get the slow path actually running. A daily voter (about 32 active keys) is the normal case
/// for the slow path: the per-ballot allowance is held down by `(hist − used)/10` in `_quota`, so with one or
/// two ballots `Hmax + Lmax` never exceeds `S`; only after thirty-odd ballots does `Lmax` approach the stake.
contract StakingTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    Staking stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address constant TREASURY = address(0x7A5E);
    address constant GENESIS = address(0x9E11);
    address constant VOTER = address(0x901E);
    address constant IDLER = address(0x1D1E); // stakes the same but never votes: fast path, the control

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0; // aligned to a multiple of delta so boundaries are not miscounted

    uint96 constant STAKE = 1_000_000e18;
    uint256 constant DIV = 3_000e18; // dividend injected

    uint256 constant DAYS = 32; // one ballot a day, building up to about 32 active keys

    mapping(uint256 => bool) internal committedAt;
    uint256 internal committedTotal;
    uint256 internal revealedCount;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 60 * DELTA; // start 60 periods back
        vm.warp(T0);

        admin = new AdminStub();
        markets = new MarketsStub();
        unrig = new Token(address(this), address(this), TREASURY, GENESIS);
        a0 = new ERC20Mock("Dai Stablecoin (mock)", "DAI", 18);
        a1 = new ERC20Mock("Wrapped Ether (mock)", "WETH", 18);

        address predictedVoting = _addrOf(address(this), vm.getNonce(address(this)) + 2);
        StakingCfg memory c = StakingCfg({
            voting: predictedVoting,
            token: address(unrig),
            asset0: address(a0),
            asset1: address(a1),
            converter: address(0xC0f7),
            ledger: address(0),
            staking: address(0),
            u0: U0,
            minterIndex: 0
        });
        stk = new Staking(c);
        o = new Outcome(address(markets), address(admin), predictedVoting);
        voting = new SovereignVoting(address(stk), address(o), U0);
        assertEq(address(voting), predictedVoting, "predicted voting");

        _fundAndStake(VOTER);
        _fundAndStake(IDLER);
    }

    function _addrOf(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _fundAndStake(address who) internal {
        unrig.transfer(who, uint256(STAKE) * 2);
        vm.startPrank(who);
        unrig.approve(address(stk), type(uint256).max);
        stk.stake(STAKE, 0);
        vm.stopPrank();
    }

    /// Sends a dividend to the staking pool and books it (`inject` counts the balance increase)
    function _inject(uint256 amount) internal {
        a0.mint(address(stk), amount);
        stk.inject(address(a0));
    }

    function _hash(uint256 mid, address voter, uint8 opt, bytes32 salt) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), mid, voter, opt, salt));
    }

    /// Opens a market that, at nowTs, is in its commit phase with its reveal deadline inside the escrow window.
    /// Commit phase = [E+120h, E+144h); the escrow window requires nowTs + 24h < R ≤ nowTs + 48h, R = E + 168h.
    /// Together these give E ∈ (nowTs − 144h, nowTs − 120h]; E = nowTs − 121h is used.
    function _openMarket(uint256 mid, uint256 nowTs) internal returns (uint40 endTime) {
        endTime = uint40(nowTs - 121 hours);
        markets.setBrief(mid, CREATOR, endTime, 3, uint40(nowTs - 200 hours));
    }

    // ============== Does the slow path really run? ==============

    /// One ballot a day, building up to about 32 active keys: the daily-voter case, which is also the
    /// normal case where `Hmax + Lmax > S` holds and `_settle` takes the slow path.
    function test_active_voter_accrues_base_dividend() public {
        _runVoter(DAYS);
        (uint256 vo0,) = stk.owedOf(VOTER);
        (uint256 io0,) = stk.owedOf(IDLER);
        log("[staking] active voter owed0", vo0);
        log("[staking] never-voting staker owed0", io0);
        assertTrue(io0 > 0, "the control (fast path) must receive the 1x-stake base dividend");
        assertTrue(vo0 > 0, "the active voter must receive the 1x-stake base dividend too");
    }

    /// Each day: open a market, commit a ballot, and reveal yesterday's ballot.
    /// Once R and a period boundary have passed after the reveal, that ballot is classified WIN and its key
    /// gets `ready` and `W > 0`. That makes `Hmax > 0`, which together with the accumulated `Lmax` exceeds
    /// `S`, so `_settle` takes the slow path.
    function _runVoter(uint256 nDays) internal {
        vm.warp(T0 + 80 hours);
        _inject(DIV);

        for (uint256 d = 0; d < nDays; ++d) {
            uint256 nowTs = T0 + 80 hours + d * DELTA;
            vm.warp(nowTs);
            stk.advance(type(uint32).max);

            // yesterday's ballot is now in its reveal phase [E+144h, E+168h) = [yesterday+23h, yesterday+47h)
            if (d > 0 && committedAt[d - 1]) {
                vm.prank(VOTER);
                voting.reveal(d, 1, bytes32(d - 1));
                revealedCount += 1;
            }

            uint256 mid = d + 1;
            _openMarket(mid, nowTs);
            uint256 q = _quotaOf(VOTER, mid);
            if (q == 0) continue;
            vm.prank(VOTER);
            voting.commit(mid, _hash(mid, VOTER, 1, bytes32(d)), uint96(q), 0);
            committedAt[d] = true;
            committedTotal += q;
        }
        assertTrue(committedTotal > 0, "voter committed something");
        assertTrue(revealedCount > 0, "voter revealed something");

        uint256 tEnd = T0 + 80 hours + nDays * DELTA;
        vm.warp(tEnd);
        stk.advance(type(uint32).max);
        _inject(DIV);

        // classify every ballot that can be classified (this writes ready / W)
        vm.warp(tEnd + 2 * DELTA);
        stk.advance(type(uint32).max);
        stk.classifyBallots(VOTER, type(uint32).max);

        // advance further and settle again: now Hmax > 0, so the slow path can be taken
        vm.warp(tEnd + 7 * DELTA);
        stk.advance(type(uint32).max);
        vm.prank(VOTER);
        stk.stake(1, type(uint32).max);
        vm.prank(IDLER);
        stk.stake(1, type(uint32).max);
    }

    /// Control: a staker who never votes only takes the fast path; `_fast` does not touch `m.aL`, so an alias
    /// between `m.aL` and `m.aP` cannot affect them
    function test_idle_staker_fast_path_accrues() public {
        vm.warp(T0 + 80 hours);
        _inject(DIV);
        vm.warp(T0 + 80 hours + 10 * DELTA);
        stk.advance(type(uint32).max);
        vm.prank(IDLER);
        stk.stake(1, 0);
        (uint256 owed0,) = stk.owedOf(IDLER);
        log("[staking] fast path owed0", owed0);
        assertTrue(owed0 > 0, "fast path accrues");
    }

    // ============== Helpers ==============

    /// previewQuota returns its result in revert data; only the first field q is read here (decoding every
    /// field would hit stack too deep)
    function _quotaOf(address voter, uint256 mid) internal returns (uint256 q) {
        (,,, uint40 startTime) = markets.brief(mid);
        (bool s, bytes memory ret) = address(stk)
            .call(
                abi.encodeWithSignature("previewQuota(address,uint256,uint40,uint32)", voter, mid, startTime, uint32(0))
            );
        assertFalse(s, "preview must revert");
        if (ret.length < 4 + 32) return 0;
        assembly {
            q := mload(add(ret, 0x24)) // skip length (0x20) and selector (4)
        }
    }

    function test_probe_04() public {
        _runVoter(4);
    }

    function test_probe_08() public {
        _runVoter(8);
    }

    function test_probe_12() public {
        _runVoter(12);
    }

    function test_probe_16() public {
        _runVoter(16);
    }

    function test_probe_20() public {
        _runVoter(20);
    }

    function test_probe_24() public {
        _runVoter(24);
    }

    function test_probe_28() public {
        _runVoter(28);
    }

    function test_probe_29() public {
        _runVoter(29);
    }

    function test_probe_30() public {
        _runVoter(30);
    }

    function test_probe_31() public {
        _runVoter(31);
    }

    function test_probe_32() public {
        _runVoter(32);
    }
}
