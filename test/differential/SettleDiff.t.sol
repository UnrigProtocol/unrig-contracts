// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Vm} from "../base/Vm.sol";
import {AdminStub, MarketsStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {Outcome} from "../../src/Outcome.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";
import {SettleOracle, RefIn, RefOut} from "../base/SettleOracle.sol";

/// Differential check of `_settle` against the reference implementation, to the wei.
///
/// The reference implementation `SettleOracle.sol` takes a `RefIn`, which `StakingOracleHarness.xBuildIn` assembles
/// following the definition of K.
contract SettleDiffTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    Outcome o;
    SovereignVoting voting;
    SettleOracle oracle;

    address constant CREATOR = address(0xC0);
    address constant TREASURY = address(0x7A5E);
    address constant GENESIS = address(0x9E11);
    address constant VOTER = address(0x901E);
    address constant IDLER = address(0x1D1E);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;

    uint96 constant STAKE = 1_000_000e18;
    uint256 constant DIV = 3_000e18;

    uint256 internal diffChecks;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 60 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        markets = new MarketsStub();
        unrig = new Token(address(this), address(this), TREASURY, GENESIS);
        a0 = new ERC20Mock("Dai Stablecoin (mock)", "DAI", 18);
        a1 = new ERC20Mock("Wrapped Ether (mock)", "WETH", 18);
        oracle = new SettleOracle();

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
        stk = new StakingOracleHarness(c);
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

    function _inject(uint256 amount) internal {
        a0.mint(address(stk), amount);
        stk.inject(address(a0));
        a1.mint(address(stk), amount / 3);
        stk.inject(address(a1));
    }

    function _hash(uint256 mid, address voter, uint8 opt, bytes32 salt) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), mid, voter, opt, salt));
    }

    function _openMarket(uint256 mid, uint256 nowTs) internal {
        markets.setBrief(mid, CREATOR, uint40(nowTs - 121 hours), 3, uint40(nowTs - 200 hours));
    }

    function _quotaOf(address voter, uint256 mid) internal returns (uint256 q) {
        (,,, uint40 startTime) = markets.brief(mid);
        (bool s, bytes memory ret) = address(stk)
            .call(
                abi.encodeWithSignature("previewQuota(address,uint256,uint40,uint32)", voter, mid, startTime, uint32(0))
            );
        assertFalse(s, "preview must revert");
        if (ret.length < 36) return 0;
        assembly { q := mload(add(ret, 0x24)) }
    }

    // ===== Differential core =====

    /// In the current state, let the reference implementation compute first, then run the `_settle` under test,
    /// and compare the eight output fields to the wei.
    function _diff(address u, string memory tag) internal {
        uint40 nowTs = uint40(block.timestamp);
        uint256[2] memory aNow = stk.xSync();

        RefIn memory x = stk.xBuildIn(u, nowTs, aNow);
        RefOut memory r = oracle.settleRef(x);

        bool held = stk.xSettle(u, aNow, nowTs);

        (uint256 ow0, uint256 ow1) = stk.xOwed(u);
        (uint256 po0, uint256 po1) = stk.xPoolOwed(u);
        (uint256 ap0, uint256 ap1) = stk.xAPaid(u);
        (, uint40 lastAt) = stk.xAcct1(u);

        assertEq(ow0, r.owed0, string.concat(tag, " owed0"));
        assertEq(ow1, r.owed1, string.concat(tag, " owed1"));
        assertEq(po0, r.pool0, string.concat(tag, " poolOwed0"));
        assertEq(po1, r.pool1, string.concat(tag, " poolOwed1"));
        assertEq(ap0, r.aPaidOut0, string.concat(tag, " aPaid0"));
        assertEq(ap1, r.aPaidOut1, string.concat(tag, " aPaid1"));
        assertEq(uint256(lastAt), r.tauS, string.concat(tag, " lastAt"));
        assertTrue(held == r.stopped, string.concat(tag, " held"));
        diffChecks += 1;
    }

    // ===== Scenarios =====

    /// Fast path: an account that never votes
    function test_diff_fast_path_idle() public {
        vm.warp(T0 + 80 hours);
        _inject(DIV);
        vm.warp(T0 + 80 hours + 10 * DELTA);
        stk.advance(type(uint32).max);
        _diff(IDLER, "idle");
        assertTrue(diffChecks == 1, "ran");
    }

    /// Vote, reveal and classify every day, with a differential check each day; the run crosses the M = 30 boundary
    function test_diff_active_voter_daily() public {
        _run(34);
        log("[diff] differential checks run", diffChecks);
        assertTrue(diffChecks > 20, "more than 20 differential checks ran");
    }

    function _run(uint256 nDays) internal {
        vm.warp(T0 + 80 hours);
        _inject(DIV);
        bool[64] memory did;

        for (uint256 d = 0; d < nDays; ++d) {
            uint256 nowTs = T0 + 80 hours + d * DELTA;
            vm.warp(nowTs);
            stk.advance(type(uint32).max);

            if (d > 0 && did[d - 1]) {
                vm.prank(VOTER);
                voting.reveal(d, 1, bytes32(d - 1));
            }
            if (d % 4 == 0) _inject(DIV / 4); // keeps the accumulator moving mid-period too

            uint256 mid = d + 1;
            _openMarket(mid, nowTs);
            uint256 q = _quotaOf(VOTER, mid);
            if (q > 0) {
                vm.prank(VOTER);
                voting.commit(mid, _hash(mid, VOTER, 1, bytes32(d)), uint96(q), 0);
                did[d] = true;
            }

            // Each day, advance about half a day before the differential check, so t1 falls mid-period
            vm.warp(nowTs + 13 hours);
            stk.advance(type(uint32).max);
            stk.classifyBallots(VOTER, type(uint32).max);
            _diff(VOTER, string.concat("d", _u(d)));
            _diff(IDLER, string.concat("i", _u(d)));
        }
    }

    // ===== Synthetic state: actually drive `_slow` =====

    /// Four keys with staggered windows: in the first segments only the ready key is in act (no stop); as the
    /// not-ready keys come in one by one, `H + Lc` goes past `S` and settlement stops.
    /// This test makes `_slow` run all three segments: `m.aL[a] = aR[a]` executes three times, which is exactly where
    /// an implementation with the aliasing bug (`m.aL = m.aP`) goes wrong.
    function test_diff_slow_path_synthetic() public {
        address u = address(0x5100);
        uint256 b = DELTA; // bnd(k) = U0 + k*DELTA

        // Four keys g = 0..3, windows [bnd(g+1), bnd(g+31))
        stk.xSetAcct1(u, 1000, uint40(U0 + 1 * b));
        stk.xSetAcct2(u, 4, 0);
        stk.xSetKey(u, 0, 0, 300, 300, 1, 1, 0, true); // ready, W = 300 → Hmax = 300
        stk.xSetKey(u, 1, 1, 300, 0, 1, 0, 0, false); // not ready, coef = 300
        stk.xSetKey(u, 2, 2, 300, 0, 1, 0, 0, false);
        stk.xSetKey(u, 3, 3, 300, 0, 1, 0, 0, false);
        // Lmax = 900, Hmax = 300 → 1200 > S = 1000 → slow path

        stk.xSetAPaid(u, 1_000, 2_000);
        stk.xSetOwed(u, 7, 9);
        stk.xSetPoolOwed(u, 11, 13);
        for (uint32 k = 1; k <= 5; ++k) {
            stk.xSetAAt(k, 1_000 + uint256(k) * 500, 2_000 + uint256(k) * 700);
        }
        for (uint32 k = 31; k <= 35; ++k) {
            stk.xSetAAt(k, 100_000, 200_000);
        }

        uint40 nowTs = uint40(U0 + 5 * b);
        uint256[2] memory aNow = [uint256(1_000 + 5 * 500), uint256(2_000 + 5 * 700)];

        RefIn memory x = stk.xBuildIn(u, nowTs, aNow);
        assertEq(x.keys.length, 4, "all four keys should be in K");
        RefOut memory r = oracle.settleRef(x);

        bool held = stk.xSettle(u, aNow, nowTs);
        (uint256 ow0, uint256 ow1) = stk.xOwed(u);
        (uint256 po0, uint256 po1) = stk.xPoolOwed(u);
        (uint256 ap0, uint256 ap1) = stk.xAPaid(u);
        (, uint40 lastAt) = stk.xAcct1(u);

        log("[slow] reference owed0", r.owed0);
        log("[slow] actual owed0", ow0);
        log("[slow] reference tauS", r.tauS);
        log("[slow] actual lastAt", uint256(lastAt));

        assertTrue(r.tauS < nowTs, "this test should stop partway (the slow path really ran)");
        assertEq(ow0, r.owed0, "slow owed0");
        assertEq(ow1, r.owed1, "slow owed1");
        assertEq(po0, r.pool0, "slow poolOwed0");
        assertEq(po1, r.pool1, "slow poolOwed1");
        assertEq(ap0, r.aPaidOut0, "slow aPaid0");
        assertEq(ap1, r.aPaidOut1, "slow aPaid1");
        assertEq(uint256(lastAt), r.tauS, "slow lastAt");
        assertTrue(held == r.stopped, "slow held");
    }

    /// Per-user fixed-point scale `P = 1e18`, not read from the implementation.
    uint256 constant P_SPEC = 1e18;

    // ===== Re-injection kind 2: clipped boost written back, `from` records the trigger =====

    /// The event is `emit RewardRecycled(ASSET[a], uint32(key), r, kind, from)`, with kind from `RecycleKind`:
    /// 0 re-injection at the end of a lock window, 1 release while nobody is staked, 2 clipped boost.
    /// The tail write-out is `if _windowsOver(u, nowTs): r = _poolAmt(u); if r ≠ 0: _b5Flush(r, u)`.
    ///
    /// For kind 1 (`StakingIgnoresAdmin.t.sol`) `from` is always `address(0)`, so a `from` hard-coded to the zero
    /// address cannot be told apart there. Only kind 2 has a non-zero `from`: `_flushG(amt, from)` records the
    /// account that triggered the write-out in the event (`StakingGlobal._flushG`).
    ///
    /// Minimal state: no keys at all (`keyTail == 0` ⇒ the `_windowsOver` loop does not run and it returns true),
    /// pool owed set to `3P + 11` / `5P + 13`, so the amounts written out are exactly 3 and 5 and the remainders
    /// `11` / `13`. The two assets' numbers differ on purpose.
    function test_recycle_kind2_records_the_trigger() public {
        address u = address(0x5102);
        uint40 nowTs = uint40(U0 + 7 * DELTA);
        vm.warp(uint256(nowTs));

        stk.xSetAcct1(u, 1_000, uint40(U0 + 1 * DELTA));
        stk.xSetAcct2(u, 0, 0); // no keys
        stk.xSetPoolOwed(u, 3 * P_SPEC + 11, 5 * P_SPEC + 13);
        assertTrue(
            stk.xWindowsOver(u, nowTs),
            unicode"precondition: no keys ⇒ all windows count as over, so the tail write-out branch runs"
        );

        uint32 nRec0 = stk.assetRaw(0).nRec;
        vm.recordLogs();
        stk.xTailFlush(u, nowTs, false);

        (uint256 cnt, uint8 kind, uint32 key, address from, uint256 amt) = _scanKind2();
        assertEq(cnt, 2, "one event per asset");
        assertEq(uint256(kind), 2, "kind = 2 (clipped boost)");
        assertEq(from, u, "from records the account that triggered the write-out, not the zero address");
        assertTrue(
            from != address(0), "precondition: from is non-zero for this kind; the kind 1 test lacks exactly this"
        );
        assertEq(uint256(key), uint256(uint32((uint256(nowTs) - U0) / DELTA)), "key = per(nowTs)");
        assertEq(amt, 5, unicode"amount in the last event (asset 1) = ⌊(5P + 13) / P⌋");

        (uint256 q0, uint256 q1) = stk.xPoolOwed(u);
        assertEq(q0, 11, "asset 0 keeps a remainder of 11 (the part below one P)");
        assertEq(q1, 13, "asset 1 keeps a remainder of 13");
        assertTrue(q0 != q1, "precondition: the two assets can be told apart");

        uint32 nRec1 = stk.assetRaw(0).nRec;
        assertTrue(nRec1 > nRec0, "the rec table actually gained entries");
        assertEq(uint256(stk.entryRaw(0, true, nRec1).s0), 3, "asset 0 rec prefix sum = amount written out, 3");
        assertEq(uint256(stk.entryRaw(1, true, stk.assetRaw(1).nRec).s0), 5, "asset 1 = 5");
    }

    /// Collects the `RewardRecycled` events recorded in this call: the count, plus the four fields of the last one.
    function _scanKind2() internal returns (uint256 cnt, uint8 kind, uint32 key, address from, uint256 amt) {
        bytes32 top = keccak256("RewardRecycled(address,uint32,uint256,uint8,address)");
        Vm.Log[] memory L = vm.getRecordedLogs();
        for (uint256 i = 0; i < L.length; ++i) {
            if (L[i].emitter != address(stk) || L[i].topics[0] != top) continue;
            (uint32 k, uint256 a, uint8 kd, address fr) = abi.decode(L[i].data, (uint32, uint256, uint8, address));
            ++cnt;
            (kind, key, from, amt) = (kd, k, fr, a);
        }
    }
}
