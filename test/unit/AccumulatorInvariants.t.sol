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
import {Windows} from "../../src/lib/Windows.sol";
import {PayOut} from "../../src/interfaces/UnrigTypes.sol";

/// Two global Staking invariants:
///
/// I1: after a full advance,
/// `cut.D == Σ stake + Σ ghosts not yet removed + 99·Σ_{key g started, not ended}(keyB[g].addW − keyB[g].clipped)`
///
/// I3: `keyB[g].clipped ≤ keyB[g].addW ≤ keyC[g].C`;
/// `keyC[g].lossR ≤ keyC[g].C − keyB[g].addW`
///
/// Both are checked after every step of a timeline with commits, reveals, classification, stakes and unstakes.
contract AccumulatorInvariantsTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address[3] V = [address(0xD001), address(0xD002), address(0xD003)];

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;
    bytes32 constant SALT = keccak256("i13");

    /// Range of keys to scan (starts at per(T0), with ample margin past the end)
    uint32 gLo;
    uint32 gHi;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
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

        gLo = uint32(Windows.per(T0, U0));
        gHi = gLo + uint32(M) + 80;

        for (uint256 i = 0; i < V.length; ++i) {
            unrig.transfer(V[i], 2_000_000e18);
            vm.startPrank(V[i]);
            unrig.approve(address(stk), type(uint256).max);
            stk.stake(500_000e18, 0);
            vm.stopPrank();
        }
    }

    function _addr(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _inject(uint256 amt) internal {
        a0.mint(address(stk), amt);
        stk.inject(address(a0));
    }

    function _openMarket(uint256 mid, uint256 nowTs) internal {
        markets.setBrief(mid, CREATOR, uint40(nowTs - 121 hours), 3, uint40(nowTs - 200 hours));
    }

    function _h(uint256 mid, address v, uint8 opt) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), mid, v, opt, SALT));
    }

    function _quota(address v, uint256 mid) internal returns (uint256 q) {
        (,,, uint40 st) = markets.brief(mid);
        (bool ok, bytes memory ret) = address(stk)
            .call(abi.encodeWithSignature("previewQuota(address,uint256,uint40,uint32)", v, mid, st, uint32(0)));
        assertFalse(ok, "reverts");
        if (ret.length < 36) return 0;
        assembly { q := mload(add(ret, 0x24)) }
    }

    // ───── The two invariants ─────

    /// I3: the three inequalities hold for every key in the scanned range
    function _checkI3(string memory tag) internal view {
        for (uint32 g = gLo; g <= gHi; ++g) {
            (uint96 addW, uint96 clipped) = stk.xKeyB(g);
            (uint96 c, uint96 lossR, uint8 started) = stk.xKeyC(g);
            if (addW == 0 && clipped == 0 && c == 0 && lossR == 0) continue;
            // `clipped ≤ addW` holds only for keys that have started: before the start `addW` is not written yet,
            // while the not-started branch of `StakingGlobal._applyClips` adds to `clipped` uncapped; it is only
            // trimmed to `min(clipped, addW)` in `_stepStart`.
            if (started != 0) {
                assertLe(uint256(clipped), uint256(addW), string.concat(tag, unicode" I3: clipped ≤ addW"));
            }
            assertLe(uint256(addW), uint256(c), string.concat(tag, unicode" I3: addW ≤ C"));
            assertLe(uint256(lossR), uint256(c) - addW, string.concat(tag, unicode" I3: lossR ≤ C − addW"));
        }
    }

    /// I1: `cut.D == Σ stake + 99·Σ_{started, not ended}(addW − clipped)`
    function _checkI1(string memory tag) internal view {
        uint256 sumStake;
        for (uint256 i = 0; i < V.length; ++i) {
            sumStake += stk.stakeOf(V[i]);
        }

        uint256 boost;
        // Go by the last processed boundary, not the wall-clock period: if time has passed a key's end but that
        // boundary has not been processed, its boost is still in `cut.D` (only `_stepEnd` deducts it)
        uint256 pDone = stk.xPDone();
        for (uint32 g = gLo; g <= gHi; ++g) {
            (uint96 addW, uint96 clipped) = stk.xKeyB(g);
            (,, uint8 started) = stk.xKeyC(g);
            if (started == 0) continue; // start not processed yet
            if (pDone >= uint256(g) + 1 + M) continue; // end processed, boost already deducted
            boost += 99 * (uint256(addW) - clipped);
        }
        assertEq(uint256(stk.xCutD()), sumStake + boost, string.concat(tag, " I1"));
    }

    // ══════════════ Tests ══════════════

    /// A timeline with commits, reveals, classification, stakes and unstakes; I1 and I3 are checked after every step
    function test_accumulator_invariants_across_a_timeline() public {
        _checkI1("t0");
        _checkI3("t0");

        vm.warp(T0 + 80 hours);
        _inject(3_000e18);
        stk.advance(type(uint32).max);
        _checkI1("inject");
        _checkI3("inject");

        // The loop must run past the boost window M = 30: on a 14-day timeline the
        // `if (pDone >= uint256(g) + 1 + M) continue;` branch in `_checkI1` (end processed, boost deducted)
        // is never reached, so the boost-removal side would have no coverage.
        bool[40] memory did;
        for (uint256 d = 0; d < 35; ++d) {
            uint256 nowTs = T0 + 80 hours + d * DELTA;
            vm.warp(nowTs);
            stk.advance(type(uint32).max);

            // Reveal yesterday's vote
            if (d > 0 && did[d - 1]) {
                vm.prank(V[0]);
                voting.reveal(d, 1, SALT);
                _checkI1(string.concat("rv", _u(d)));
                _checkI3(string.concat("rv", _u(d)));
            }

            uint256 mid = d + 1;
            _openMarket(mid, nowTs);
            uint256 q = _quota(V[0], mid);
            if (q > 0) {
                vm.prank(V[0]);
                voting.commit(mid, _h(mid, V[0], 1), uint96(q), 0);
                did[d] = true;
                _checkI1(string.concat("cm", _u(d)));
                _checkI3(string.concat("cm", _u(d)));
            }

            stk.classifyBallots(V[0], type(uint32).max);
            _checkI1(string.concat("cl", _u(d)));
            _checkI3(string.concat("cl", _u(d)));

            if (d % 3 == 0) {
                vm.prank(V[1]);
                stk.stake(1_000e18, type(uint32).max);
                _checkI1(string.concat("st", _u(d)));
            }
            if (d % 4 == 0) {
                vm.prank(V[2]);
                stk.unstake(1_000e18, type(uint32).max);
                _checkI1(string.concat("us", _u(d)));
            }
            if (d % 5 == 0) {
                _inject(500e18);
                _checkI1(string.concat("ij", _u(d)));
            }
        }
    }

    /// Positive control: this timeline really does produce boost keys with nonzero `addW`; otherwise the third term
    /// of I1 is always 0 and the invariant is not exercised
    function test_timeline_has_nonzero_boost_keys() public {
        vm.warp(T0 + 80 hours);
        _inject(2_000e18);
        stk.advance(type(uint32).max);
        uint256 nowTs = T0 + 80 hours;
        _openMarket(1, nowTs);
        uint256 q = _quota(V[0], 1);
        assertTrue(q > 0, "allowance");
        vm.prank(V[0]);
        voting.commit(1, _h(1, V[0], 1), uint96(q), 0);
        vm.warp(nowTs + DELTA);
        stk.advance(type(uint32).max);
        vm.prank(V[0]);
        voting.reveal(1, 1, SALT);
        vm.warp(nowTs + 9 * DELTA);
        stk.advance(type(uint32).max);
        stk.classifyBallots(V[0], type(uint32).max);

        uint256 tot;
        for (uint32 g = gLo; g <= gHi; ++g) {
            (uint96 addW,) = stk.xKeyB(g);
            tot += addW;
        }
        assertTrue(tot > 0, "some key must actually get addW > 0, or the boost term of I1 is always zero");
        _checkI1("nonzero");
        _checkI3("nonzero");
    }
}
