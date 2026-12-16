// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";
import {SettleOracle, RefIn, RefOut} from "../base/SettleOracle.sol";

/// Randomized differential check: random timeline × random key table, matched against the reference implementation
/// to the wei.
///
/// Why randomize at the level of synthetic state: end-to-end scenarios driven by SovereignVoting almost always stay on
/// the fast path (`_quota` keeps Σ commitments within stake, so `Hmax + Lmax ≤ S` always holds) and never reach the
/// slow path.
///
/// When the inputs are inconsistent (the reference implementation rejects them with a `Ref*` error), the run is
/// skipped and counted; the skip rate is logged so that "all green" cannot secretly mean "all skipped".
contract SettleFuzzTest is TestBase {
    AdminStub admin;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    SettleOracle oracle;

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;

    // Selectors of the reference implementation's "inconsistent input" errors; a run that hits one is skipped
    bytes4[7] internal REJECTS = [
        bytes4(keccak256("RefLastUAfterNow(uint256,uint256)")),
        bytes4(keccak256("RefBadWindowParams(uint256,uint256)")),
        bytes4(keccak256("RefBadABLength(uint256,uint256,uint256)")),
        bytes4(keccak256("RefABInconsistent(uint256)")),
        bytes4(keccak256("RefABMissing(uint256)")),
        bytes4(keccak256("RefCoefUnderflow(uint256)")),
        bytes4(keccak256("RefI5Violated(uint256,uint256)"))
    ];

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        unrig = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0 = new ERC20Mock("DAI", "DAI", 18);
        a1 = new ERC20Mock("WETH", "WETH", 18);
        oracle = new SettleOracle();
        stk = new StakingOracleHarness(
            StakingCfg({
                voting: address(0xC0C0),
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
    }

    function _bnd(uint256 k) internal view returns (uint256) {
        return U0 + k * DELTA;
    }

    function _rand(uint256 seed, uint256 salt) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, salt)));
    }

    /// Builds a random but structurally consistent personal ledger state; returns (user, nowTs, aNow).
    /// Split into several small functions only to stay within the legacy backend's 16-slot stack limit.
    function _build(uint256 seed) internal returns (address u, uint40 nowTs, uint256[2] memory aNow) {
        u = address(uint160(0x50000 + (seed % 4096)));
        uint256 p0 = bound(_rand(seed, 1), 30, 60);
        uint256 nK = bound(_rand(seed, 2), 0, 6);
        uint32[] memory gs = _pickKeys(seed, p0, nK);

        _fillAcc(seed, gs, p0);

        uint256 span = bound(_rand(seed, 6), 1, 10);
        bool same = _sameSecond(seed);
        nowTs =
            uint40(_bnd(p0 + 1 + span) + (same && _rand(seed, 32) % 3 == 0 ? 0 : bound(_rand(seed, 7), 0, DELTA - 1)));
        {
            // Same-second mode: t1 == nowTs, and in a third of these samples nowTs sits on a boundary (giving keys
            // with sB == nowTs / eB == nowTs)
            uint256 t1 = same ? uint256(nowTs) : _bnd(p0 + 1) + bound(_rand(seed, 5), 0, DELTA - 1);
            uint96 stake_ = uint96(bound(_rand(seed, 8), 1, 1e24));
            stk.xSetAcct1(u, stake_, uint40(t1));
            stk.xSetAcct2(u, uint32(nK), 0);
            _fillKeys(seed, u, gs, stake_);
        }
        _fillPaid(seed, u, p0);

        if (same) {
            // aPaid lags A(nowTs): within the same second a smaller cut.D made A jump (the increment may be 0,
            // which is the early-return case)
            (uint256 ap0, uint256 ap1) = stk.xAPaid(u);
            aNow = [ap0 + bound(_rand(seed, 33), 0, 5e5), ap1 + bound(_rand(seed, 34), 0, 5e5)];
        } else {
            (uint256 n0, uint256 n1) = stk.xAAt(uint32(p0 + 1 + span));
            aNow = [n0, n1];
        }
    }

    /// A quarter of the samples take the "same second, aPaid lagging" case (zero-length span)
    function _sameSecond(uint256 seed) internal pure returns (bool) {
        return _rand(seed, 31) % 4 == 0;
    }

    /// Period numbers of the keys. Two layouts:
    /// (1) consecutive `p0, p0+1, …` (windows overlap heavily; the easiest way into the slow path);
    /// (2) spaced M apart, starting at `p0 − 25`, so that key i's `g+1+M` equals key i+1's `g+1` and that shared
    ///     boundary falls inside [t1, nowTs): only then do both keys enter K together.
    ///     An implementation that looks up a value by a linear scan over boundary indices hits another key's
    ///     unfilled slot here.
    function _pickKeys(uint256 seed, uint256 p0, uint256 nK) internal view returns (uint32[] memory gs) {
        gs = new uint32[](nK);
        bool stride = _rand(seed, 20) % 3 == 0;
        for (uint256 i = 0; i < nK; ++i) {
            gs[i] = uint32(stride ? (p0 - 25) + i * M : p0 + i);
        }
    }

    /// The accumulator increases monotonically on [minG+1, maxG+1+M+2]; only the range that is actually read is filled
    function _fillAcc(uint256 seed, uint32[] memory gs, uint256 p0) internal {
        uint256 lo = p0;
        uint256 hi = p0 + 14;
        for (uint256 i = 0; i < gs.length; ++i) {
            if (uint256(gs[i]) + 1 < lo) lo = uint256(gs[i]) + 1;
            if (uint256(gs[i]) + 1 + M + 2 > hi) hi = uint256(gs[i]) + 1 + M + 2;
        }
        uint256 acc0 = bound(_rand(seed, 3), 0, 1e6);
        uint256 acc1 = bound(_rand(seed, 4), 0, 1e6);
        for (uint256 k = lo; k <= hi; ++k) {
            stk.xSetAAt(uint32(k), acc0, acc1);
            acc0 += bound(_rand(seed, 100 + k), 0, 5e5);
            acc1 += bound(_rand(seed, 200 + k), 0, 5e5);
        }
    }

    /// Keys: `coef = c − X − (ready ? W : 0)` must not underflow; Σcoef is kept within stake where possible, so the
    /// sample is not rejected with RefI5Violated (every settled sub-segment must have Lc ≤ S)
    function _fillKeys(uint256 seed, address u, uint32[] memory gs, uint96 stake_) internal {
        uint256 budget = stake_;
        for (uint256 i = 0; i < gs.length; ++i) {
            uint96 c = uint96(bound(_rand(seed, 300 + i), 0, budget == 0 ? 1 : budget));
            bool ready = _rand(seed, 400 + i) % 2 == 0;
            uint96 W = ready ? uint96(bound(_rand(seed, 500 + i), 0, c)) : 0;
            uint96 X = uint96(bound(_rand(seed, 600 + i), 0, c - W));
            stk.xSetKey(u, uint32(i), gs[i], c, W, 1, ready ? 1 : 0, X, ready);
            uint256 coef = uint256(c) - X - (ready ? W : 0);
            budget = budget > coef ? budget - coef : 0;
        }
    }

    /// aPaid lies between aAt[p0+1] and aAt[p0+2]; owed / poolOwed start from a random base
    function _fillPaid(uint256 seed, address u, uint256 p0) internal {
        (uint256 lo0, uint256 lo1) = stk.xAAt(uint32(p0 + 1));
        (uint256 hi0, uint256 hi1) = stk.xAAt(uint32(p0 + 2));
        stk.xSetAPaid(u, lo0 + ((hi0 - lo0) / 2), lo1 + ((hi1 - lo1) / 2));
        stk.xSetOwed(u, bound(_rand(seed, 10), 0, 1e30), bound(_rand(seed, 11), 0, 1e30));
        stk.xSetPoolOwed(u, bound(_rand(seed, 12), 0, 1e24), bound(_rand(seed, 13), 0, 1e24));
    }

    /// Two keys share a boundary index: key i's `g+1+M` equals key j's `g+1`
    function _hasSharedBoundary(RefIn memory x) internal pure returns (bool) {
        for (uint256 i = 0; i < x.keys.length; ++i) {
            for (uint256 j = 0; j < x.keys.length; ++j) {
                if (uint256(x.keys[i].g) + 1 + x.m == uint256(x.keys[j].g) + 1) return true;
            }
        }
        return false;
    }

    function _isReject(bytes memory err) internal view returns (bool) {
        if (err.length < 4) return false;
        bytes4 sel = bytes4(err[0]) | (bytes4(err[1]) >> 8) | (bytes4(err[2]) >> 16) | (bytes4(err[3]) >> 24);
        for (uint256 i = 0; i < REJECTS.length; ++i) {
            if (sel == REJECTS[i]) return true;
        }
        return false;
    }

    /// Random timeline × random key table: `_settle` matches the reference implementation to the wei
    function testFuzz_settle_matches_oracle(uint256 seed) public {
        (address u, uint40 nowTs, uint256[2] memory aNow) = _build(seed);

        RefIn memory x = stk.xBuildIn(u, nowTs, aNow);

        RefOut memory r;
        bool refOk;
        try oracle.settleRef(x) returns (RefOut memory rr) {
            r = rr;
            refOk = true;
        } catch (bytes memory err) {
            if (_isReject(err)) return; // inconsistent input: skip
            refOk = false; // the reference implementation fails too (e.g. a checked subtraction): so must the contract
        }

        if (!refOk) {
            (bool ok,) =
                address(stk).call(abi.encodeWithSignature("xSettle(address,uint256[2],uint40)", u, aNow, nowTs));
            assertFalse(ok, "when the reference implementation reverts, the implementation under test must revert too");
            return;
        }

        bool held = stk.xSettle(u, aNow, nowTs);
        (uint256 ow0, uint256 ow1) = stk.xOwed(u);
        (uint256 po0, uint256 po1) = stk.xPoolOwed(u);
        (uint256 ap0, uint256 ap1) = stk.xAPaid(u);
        (, uint40 lastAt) = stk.xAcct1(u);

        assertEq(ow0, r.owed0, "owed0");
        assertEq(ow1, r.owed1, "owed1");
        assertEq(po0, r.pool0, "poolOwed0");
        assertEq(po1, r.pool1, "poolOwed1");
        assertEq(ap0, r.aPaidOut0, "aPaid0");
        assertEq(ap1, r.aPaidOut1, "aPaid1");
        assertEq(uint256(lastAt), r.tauS, "lastAt");
        assertTrue(held == r.stopped, "held");
    }

    /// Separate census: how many samples are rejected and how many actually reach the slow path, so that "all green"
    /// cannot secretly mean "all skipped". Zero-length-span samples (same second, aPaid lagging) are compared to the
    /// wei here, with fixed seeds rather than fuzzing luck.
    function test_fuzz_coverage_census() public {
        uint256 total = 200;
        uint256 rejected;
        uint256 compared;
        uint256 slow;
        uint256 stopped;
        uint256 refReverted;
        uint256 shared;
        uint256[4] memory zs; // zero-length: compared / of which slow path / of which stopped / mismatches
        for (uint256 s = 0; s < total; ++s) {
            (address u, uint40 nowTs, uint256[2] memory aNow) = _build(s * 7919 + 13);
            RefIn memory x = stk.xBuildIn(u, nowTs, aNow);
            RefOut memory r;
            bool ok = true;
            try oracle.settleRef(x) returns (RefOut memory rr) {
                r = rr;
            } catch (bytes memory err) {
                ok = false;
                if (_isReject(err)) rejected += 1;
                else refReverted += 1;
            }
            if (!ok) continue;
            // Slow-path criterion: Hmax + Lmax > S
            uint256 lmax;
            uint256 hmax;
            for (uint256 i = 0; i < x.keys.length; ++i) {
                uint256 coef = x.keys[i].c - x.keys[i].X - (x.keys[i].ready ? x.keys[i].W : 0);
                lmax += coef;
                if (x.keys[i].ready && x.keys[i].W > 0) {
                    uint256 v = x.keys[i].W < x.stake ? x.keys[i].W : x.stake;
                    if (v > hmax) hmax = v;
                }
            }
            if (hmax + lmax > x.stake) slow += 1;
            if (r.stopped) stopped += 1;
            if (_hasSharedBoundary(x)) shared += 1;
            _countZero(x, r.stopped, zs);
            // Zero-length samples compared to the wei (fixed seeds, so always reached)
            if (!_settleAndCheck(u, aNow, nowTs, x, r)) zs[3] += 1;
            compared += 1;
        }
        log("[census] total samples", total);
        log("[census] rejected by the reference implementation (inconsistent input)", rejected);
        log("[census] actually compared", compared);
        log("[census] of which slow path", slow);
        log("[census] of which stopped partway", stopped);
        log("[census] reference implementation reverted (contract must revert too)", refReverted);
        log("[census] of which two keys share a boundary index", shared);
        log("[census] zero-length span (same second, aPaid lagging) compared", zs[0]);
        log("[census] of which slow path", zs[1]);
        log("[census] of which stopped", zs[2]);
        log("[census] zero-length samples that differ from the reference implementation", zs[3]);
        assertTrue(compared * 2 > total, "over half the samples must be compared, or this differential check is empty");
        assertTrue(slow > 0, "some samples must actually take the slow path");
        // A shared boundary index means two keys' slots carry the same boundary's value; this is where the
        // reference implementation's cross-check between those slots matters.
        assertTrue(shared > 0, "some samples must have two keys sharing a boundary index");
        assertTrue(zs[1] > 0, "some zero-length-span samples must actually take the slow path");
        assertTrue(zs[2] > 0, "some zero-length-span samples must stop at that point");
        // An implementation that only checks `lastAt == nowTs` for the early return gets the zero-length samples
        // that take the slow path wrong.
        assertEq(zs[3], 0, "zero-length samples must match the reference implementation to the wei");
    }

    /// Runs the `_settle` under test; zero-length samples are also compared to the reference implementation to the wei.
    /// Returns false for a zero-length sample that does not match (counted, then asserted to be 0 at the end, so the
    /// counts are logged first)
    function _settleAndCheck(address u, uint256[2] memory aNow, uint40 nowTs, RefIn memory x, RefOut memory r)
        internal
        returns (bool)
    {
        bool held = stk.xSettle(u, aNow, nowTs);
        if (x.lastAt != x.nowTs) return true;
        return _matches(u, r, held);
    }

    /// The state after settlement matches the reference implementation to the wei
    function _matches(address u, RefOut memory r, bool held) internal view returns (bool) {
        (uint256 ow0, uint256 ow1) = stk.xOwed(u);
        (uint256 po0, uint256 po1) = stk.xPoolOwed(u);
        (uint256 ap0, uint256 ap1) = stk.xAPaid(u);
        (, uint40 lastAt) = stk.xAcct1(u);
        return ow0 == r.owed0 && ow1 == r.owed1 && po0 == r.pool0 && po1 == r.pool1 && ap0 == r.aPaidOut0
            && ap1 == r.aPaidOut1 && uint256(lastAt) == r.tauS && held == r.stopped;
    }

    /// Counts zero-length-span samples (split out only to stay within the legacy backend's stack limit)
    function _countZero(RefIn memory x, bool stopped_, uint256[4] memory zs) internal pure {
        if (x.lastAt != x.nowTs || (x.aPaid0 == x.aNow0 && x.aPaid1 == x.aNow1)) return;
        zs[0] += 1;
        if (_slowAtPoint(x)) zs[1] += 1;
        if (stopped_) zs[2] += 1;
    }

    /// Fast/slow path criterion on a zero-length span: count only keys with sB < nowTs < eB (the same expression the
    /// contract's key loop uses at t1 == nowTs)
    function _slowAtPoint(RefIn memory x) internal pure returns (bool) {
        uint256 lmax;
        uint256 hmax;
        for (uint256 i = 0; i < x.keys.length; ++i) {
            uint256 sB = x.u0 + (uint256(x.keys[i].g) + 1) * x.delta;
            uint256 eB = x.u0 + (uint256(x.keys[i].g) + 1 + x.m) * x.delta;
            if (!(sB < x.nowTs && x.nowTs < eB)) continue;
            lmax += x.keys[i].c - x.keys[i].X - (x.keys[i].ready ? x.keys[i].W : 0);
            if (x.keys[i].ready && x.keys[i].W > 0) {
                uint256 v = x.keys[i].W < x.stake ? x.keys[i].W : x.stake;
                if (v > hmax) hmax = v;
            }
        }
        return hmax + lmax > x.stake;
    }
}
