// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakeLedger} from "../../src/split/StakeLedger.sol";
import {StakeVote} from "../../src/split/StakeVote.sol";
import {StakeFundHarness} from "../base/StakeFundHarness.sol";
import {Windows} from "../../src/lib/Windows.sol";

/// The width of `StakeVote._keyWindow()`.
///
/// The single-contract layout's `StakingPersonal._lockedQ` scans the whole key list; the split layout's
/// `StakeVote._lockedQ` reads only the last `w` keys.
///
/// Arithmetic (mainnet Δ=86400, M=30):
/// · both layouts use the same stop condition: break only when `g + M + 2 <= pt` ⟹ the scanned keys have
///   `g ≥ pt − M − 1 = pt − 31`
/// · `g = per(revealEndAt)`, and `Windows.escrowWindow` allows `R ≤ nowTs + 48h` ⟹ the largest `g` is `pt + 2`
/// · so at most `[pt−31, pt+2]` = 34 keys are unexpired at once (i.e. `M + 4`)
///
/// The guard `if (lo > 0 && rel == 0) revert` means "the list was truncated, so every key outside the window
/// has expired and `_scanStart` should never fall back to relative 0". But if the number of live keys equals
/// the window width exactly, the truncated list holds no expired key, falling back to 0 is normal, and the
/// guard would wrongly treat it as an error.
///
/// The correct width is one more than the maximum number of live keys, so the truncated list always holds an
/// expired key to break on: `M + 3 + q` = 35.
///
/// Test 2 guards against fooling ourselves: it shows the fixture itself works and the boundary sits exactly
/// at 34, rather than "any pile of keys reverts".
contract KeyWindowWidthTest is TestBase {
    AdminStub admin;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakeLedger ledger;
    StakeFundHarness fund;
    StakeVote vote;

    address constant U = address(0x10A0);
    address constant VOTING = address(0xC0C0);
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

        uint64 n = vm.getNonce(address(this));
        address pFund = _addr(address(this), n + 1);
        address pVote = _addr(address(this), n + 2);
        ledger = new StakeLedger(_cfg(address(0), pFund));
        fund = new StakeFundHarness(_cfg(address(ledger), pFund), pVote);
        vote = new StakeVote(VOTING, address(fund), address(unrig), U0, 0);
    }

    function _addr(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _cfg(address ledger_, address staking_) internal view returns (StakingCfg memory) {
        return StakingCfg({
            voting: VOTING,
            token: address(unrig),
            asset0: address(a0),
            asset1: address(a1),
            converter: address(0xC0f7),
            ledger: ledger_,
            staking: staking_,
            u0: U0,
            minterIndex: 0
        });
    }

    /// Lays out a key list: key `0` expired long ago, `1..liveCount` are consecutive live keys,
    /// and the last one sits at `pt + 2` (the furthest `escrowWindow` allows).
    /// `c = X = W = 0`, so even if the sum is reached it is 0: these tests only check whether the scan gets
    /// there, not the value.
    function _layout(uint32 liveCount, bool firstWindowedIsDead) internal {
        uint32 pt = uint32(Windows.per(uint40(T0), U0));
        uint32 tail = liveCount + 1;
        fund.xSetAcct1(U, 0, uint40(T0));
        fund.xSetAcct2(U, tail, 0);
        fund.xSetKey(U, 0, pt - 100, 0, 0, 1, 0, 0, false); // ancient key: g + 32 <= pt, certainly expired
        // live keys counted down from the top: the last = pt + 2, each earlier one 1 lower
        for (uint32 j = 0; j < liveCount; ++j) {
            uint32 g = pt + 2 - (liveCount - 1 - j);
            if (firstWindowedIsDead && j == 0) g = pt - 100; // test 2: make the first key in the window expired
            fund.xSetKey(U, j + 1, g, 0, 0, 1, 0, 0, false);
        }
    }

    function _quota() internal returns (uint256) {
        return vote.quotaOf(U, 1, uint40(T0 - 200 hours));
    }

    // ============== Test 1: 34 live keys ==============

    /// Exactly 34 unexpired keys, `tail = 35`; returns 0 and does not revert.
    function test_full_window_must_not_revert() public {
        _layout(34, false);
        uint256 q = _quota();
        assertEq(
            q,
            uint256(0),
            "34 live keys filling the window is valid and must not revert; keys are all zero, so the allowance is 0"
        );
    }

    // ============== Test 2: 33 live keys (positive control) ==============

    /// Same `tail = 35`, with the earliest key in the window replaced by an expired one.
    /// The scan can break ⟹ `rel != 0` ⟹ the guard does not fire.
    /// It is here to show the fixture is sound and the boundary sits exactly at 34: one live key fewer is fine.
    function test_one_dead_key_in_window_works_today() public {
        _layout(34, true);
        uint256 q = _quota();
        assertEq(q, uint256(0), "with an expired key in the window the scan can break, so it must return normally");
    }

    // ============== Test 3: pin the premise "largest g = pt + 2" itself ==============

    /// Test 1's arithmetic rests on one premise: `escrowWindow` really allows `R = nowTs + 48h`,
    /// so `g` really can reach `pt + 2`. Unless that premise is pinned, test 1 is only worked out by hand,
    /// not measured. This test asks `Windows` directly how many periods apart `per(nowTs + 48h)` and
    /// `per(nowTs)` are. It is also the condition under which this width holds: if `q` changes (e.g. Δ is
    /// not 1 day), the correct width must change with it.
    function test_max_period_offset_is_two() public {
        uint40 nowTs = uint40(T0);
        uint256 pt = Windows.per(nowTs, U0);
        uint256 pMax = Windows.per(uint40(uint256(nowTs) + 48 hours), U0);
        assertEq(pMax - pt, uint256(2), unicode"mainnet Δ = 1 day: escrow window reaches 48h ⟹ max period offset +2");
        uint256 q = (48 hours + DELTA - 1) / DELTA;
        assertEq(q, uint256(2), unicode"the ⌈48h/Δ⌉ in _keyWindow is this 2");
        // the window must be strictly wider than the max number of live keys = (pt+2) − (pt−M−1) + 1 = M + 4
        assertEq(M + 3 + q, M + 4 + 1, "correct width = max live keys + 1, which is where M+3+q comes from");
    }
}
