// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";

/// Targeted tests; each one states which broken implementation must make it fail.
/// Covers the checkpoint binary search and two properties of the previews.
contract CheckpointAndPreviewTest is TestBase {
    AdminStub admin;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;

    address constant U = address(0xD4D4);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        unrig = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0 = new ERC20Mock("DAI", "DAI", 18);
        a1 = new ERC20Mock("WETH", "WETH", 18);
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

    // ══════════════ balBefore ══════════════

    /// Stake recorded in the very second of the lookback point does not count (strictly less than).
    /// An implementation that writes `ckpt[u][mid].at < p` as `<=` must fail this test.
    function test_strictly_less_than() public {
        stk.xCheckpoint(U, uint40(T0), 100);
        stk.xCheckpoint(U, uint40(T0 + 10), 200);

        assertEq(stk.xBalBefore(U, T0), 0, "lookback point == first entry's at: strictly less, so not picked");
        assertEq(stk.xBalBefore(U, T0 + 1), 100, "lookback point 1 second later: picked");
        assertEq(stk.xBalBefore(U, T0 + 10), 100, "lookback point == second entry's at: still the first entry");
        assertEq(stk.xBalBefore(U, T0 + 11), 200, "second entry only from 1 second later");
    }

    /// Two changes in the same second keep only the last one.
    /// An implementation that always appends, instead of overwriting the last entry when the timestamp is the
    /// same, must fail this test.
    function test_same_second_overwrites_last() public {
        stk.xCheckpoint(U, uint40(T0), 100);
        assertEq(uint256(stk.xNCkpt(U)), 1, "one entry");
        stk.xCheckpoint(U, uint40(T0), 300); // again in the same second
        assertEq(uint256(stk.xNCkpt(U)), 1, "no second entry in the same second");
        (, uint96 bal) = stk.xCkptAt(U, 0);
        assertEq(uint256(bal), 300, "keeps the last value");
        assertEq(stk.xBalBefore(U, T0 + 1), 300, "binary search reads the last value too");
    }

    /// Matches a reference at every point (a linear scan; the binary search must give the same answer)
    function test_binary_search_matches_linear_scan() public {
        uint40[8] memory us = [
            uint40(T0),
            uint40(T0 + 5),
            uint40(T0 + 5),
            uint40(T0 + 9),
            uint40(T0 + 40),
            uint40(T0 + 41),
            uint40(T0 + 100),
            uint40(T0 + 100)
        ];
        uint96[8] memory bs = [uint96(10), 20, 25, 30, 40, 50, 60, 65];
        for (uint256 i = 0; i < us.length; ++i) {
            stk.xCheckpoint(U, us[i], bs[i]);
        }

        for (uint256 p = T0 - 2; p <= T0 + 103; ++p) {
            // Linear reference: bal of the last entry with at < p, or 0 if there is none
            uint256 want;
            for (uint256 i = 0; i < us.length; ++i) {
                if (uint256(us[i]) < p) want = bs[i]; // the same second overwrites, so the later entry wins
            }
            assertEq(stk.xBalBefore(U, p), want, "binary search and linear scan must agree");
        }
    }

    // ══════════════ Two preview properties ══════════════

    /// `previewUnstake` satisfies `occupied + locked == lockedUpper`.
    /// An implementation that gets any of the three wrong must fail this test.
    function test_occupied_plus_locked_equals_lockedUpper() public {
        uint256 p0 = 50;
        for (uint256 k = p0; k <= p0 + M + 4; ++k) {
            stk.xSetAAt(uint32(k), 0, 0);
        }
        stk.xSetAcct1(U, 1000, uint40(U0 + (p0 + 1) * DELTA));
        stk.xSetAcct2(U, 3, 0);
        stk.xSetKey(U, 0, uint32(p0), 300, 100, 1, 1, 0, true);
        stk.xSetKey(U, 1, uint32(p0 + 1), 200, 0, 1, 0, 0, false);
        stk.xSetKey(U, 2, uint32(p0 + 2), 150, 0, 1, 0, 50, false);

        vm.warp(U0 + (p0 + 2) * DELTA);
        (uint256 upper, uint256 occupied, uint256 locked) = _previewUnstake(U);
        log("[preview] lockedUpper", upper);
        log("[preview] occupied", occupied);
        log("[preview] locked", locked);
        assertEq(occupied + locked, upper, "occupied + locked must equal lockedUpper exactly");
        assertEq(upper, stk.xLockedUpper(U, uint40(block.timestamp)), "same value as _lockedUpper");
    }

    /// Previews always return their data through a `Preview…` revert, never by reverting with `ClassifyFirst`.
    /// An implementation that makes a preview revert with ClassifyFirst while settlement is held must fail
    /// this test.
    function test_previews_never_revert_with_ClassifyFirst() public {
        uint256 p0 = 50;
        for (uint256 k = p0; k <= p0 + M + 4; ++k) {
            stk.xSetAAt(uint32(k), 0, 0);
        }
        stk.xSetAcct1(U, 1000, uint40(U0 + (p0 + 1) * DELTA));
        stk.xSetAcct2(U, 2, 0);
        stk.xSetKey(U, 0, uint32(p0), 900, 800, 1, 1, 0, true);
        stk.xSetKey(U, 1, uint32(p0 + 1), 900, 0, 1, 0, 0, false); // reaches the line, so settlement will stop here
        vm.warp(U0 + (p0 + 3) * DELTA);

        bytes4 classifyFirst = bytes4(keccak256("ClassifyFirst()"));
        string[4] memory sigs = [
            "previewClaim(address,uint32)",
            "previewUnstake(address,uint32)",
            "previewBoost(address)",
            "previewQuota(address,uint256,uint40,uint32)"
        ];
        for (uint256 i = 0; i < sigs.length; ++i) {
            bytes memory data = i == 2
                ? abi.encodeWithSignature(sigs[i], U)
                : (i == 3
                        ? abi.encodeWithSignature(sigs[i], U, uint256(1), uint40(0), uint32(0))
                        : abi.encodeWithSignature(sigs[i], U, uint32(0)));
            (bool ok, bytes memory ret) = address(stk).call(data);
            assertFalse(ok, "previews always return via revert");
            assertTrue(ret.length >= 4, "must carry revert data");
            bytes4 sel = bytes4(ret[0]) | (bytes4(ret[1]) >> 8) | (bytes4(ret[2]) >> 16) | (bytes4(ret[3]) >> 24);
            assertTrue(sel != classifyFirst, "a preview must not revert with ClassifyFirst");
        }
    }

    function _previewUnstake(address u) internal returns (uint256 upper, uint256 occupied, uint256 locked) {
        (bool ok, bytes memory ret) =
            address(stk).call(abi.encodeWithSignature("previewUnstake(address,uint32)", u, uint32(0)));
        assertFalse(ok, "must revert");
        // PreviewUnstake(stake, free, lockedUpper, occupied, locked, more, held)
        assembly {
            upper := mload(add(ret, 0x64)) // offset 4 + 2*32 past the length word
            occupied := mload(add(ret, 0x84))
            locked := mload(add(ret, 0xa4))
        }
    }
}
