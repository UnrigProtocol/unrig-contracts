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

/// Lookback cap in the split layout.
///
/// The `QuotaCells.t.sol` tests all target the single-contract layout (`StakingPersonal._nextEffective` + `_quota`),
/// but the split layout has its own copy of the same formula: `StakeVote._nextEffective` + `StakeVote._quota`, which
/// reads the fund ledger by raw slot. Some mutations of it are caught only on the execution path (where
/// `setVoteEscrow` actually writes `nextCap` to storage), and the split layout's vote ledger only accepts the real
/// SovereignVoting, so, as in `QuotaCells.t.sol`, `VOTING` is set to an EOA here.
///
/// Numbers: 1,000 three days ago, current stake 400, 300 occupied → uncapped 70, capped 10.
contract QuotaLookbackSplitTest is TestBase {
    AdminStub admin;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakeLedger ledger;
    StakeFundHarness fund;
    StakeVote vote;

    address constant U = address(0x10A0);
    address constant VOTING = address(0xC0C0);
    address constant NEXT_MINTER = address(0x11E4);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;

    uint96 constant OLD_BAL = 1000;
    uint96 constant NOW_STAKE = 400;
    uint96 constant OCCUPIED = 300;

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
        assertEq(address(fund), pFund, "predicted fund ledger address must match");
        assertEq(address(vote), pVote, "predicted vote ledger address must match");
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

    /// Sets up the case's state (exactly the same numbers as `QuotaCells.t.sol::_setup`).
    /// Nothing is set up on the global ledger: `aAt` at an unprocessed boundary returns all zeros anyway, the same
    /// zeros the single-contract test sets explicitly.
    function _setup(uint256 midBal) internal {
        vm.warp(T0 - 100 hours);
        fund.xCheckpoint(U, uint40(T0 - 100 hours), OLD_BAL); // the entry from 3 days ago
        vm.warp(midBal);
        fund.xCheckpoint(U, uint40(midBal), NOW_STAKE); // drops to 400
        vm.warp(T0);

        fund.xSetAcct1(U, NOW_STAKE, uint40(T0));
        fund.xSetAcct2(U, 1, 0);
        // A key still inside its lock window, not ready: coef = c − X − W = 300
        fund.xSetKey(U, 0, uint32(Windows.per(T0, U0)), OCCUPIED, 0, 1, 0, 0, false);
    }

    function _minterAt(uint256 i) internal view returns (address m, uint40 eff) {
        return unrig.minterAt(i);
    }

    /// Read-only view: the vote ledger's `quotaOf` (what Lens's `previewQuota` goes through).
    /// `floorAt` is set to a very early time so that `max(effAt, floorAt) == effAt`.
    function _q() internal returns (uint256) {
        return vote.quotaOf(U, 1, uint40(T0 - 200 hours));
    }

    /// One successful escrow booking through voting (an EOA); escrow window `nowTs + 36h`
    function _escrowOk(uint96 amount) internal {
        vm.prank(VOTING);
        vote.setVoteEscrow(U, 1, amount, uint40(block.timestamp + 36 hours), uint40(T0 - 200 hours), 0);
    }

    /// Allowance on the execution path: hit `VoteQuotaExceeded(amount, quota)` with an amount that is certain to
    /// exceed it, and read `quota` from the revert data. This call reverts, so it leaves no cache behind itself.
    function _escrowQuota() internal returns (uint256 q) {
        vm.prank(VOTING);
        (bool ok, bytes memory ret) = address(vote)
            .call(
                abi.encodeWithSignature(
                    "setVoteEscrow(address,uint256,uint96,uint40,uint40,uint32)",
                    U,
                    uint256(1),
                    type(uint96).max,
                    uint40(block.timestamp + 36 hours),
                    uint40(T0 - 200 hours),
                    uint32(0)
                )
            );
        assertFalse(ok, "certain to exceed the allowance, so the allowance check must stop it");
        assertTrue(ret.length >= 68, "precondition: the revert data carries both arguments");
        assembly {
            q := mload(add(ret, 0x44)) // past the 4-byte selector and the first argument
        }
    }

    // ══════════════ Positive baseline: same numbers, same answer in both layouts ══════════════

    /// No next registration: `hist` is the 1,000 from 3 days ago → `(1000 − 300)/10 = 70`.
    /// Same numbers and same answer as `QuotaCells.t.sol::test_cell1_no_next_minter`.
    function test_cell1_no_next_minter() public {
        _setup(T0 - 10 hours);
        assertEq(_q(), 70, "the base is the 1,000 from 3 days ago, not the current stake 400");
        assertEq(_escrowQuota(), 70, "the same number on the execution path");
    }

    // ══════════════ Two defects only the execution path catches ══════════════

    /// (1) A pass through the execution path while the minter is pending must leave no stale cache once it is revoked.
    ///
    /// With the `!minterEffective(e)` check removed from `StakeVote._nextEffective`, the pending entry is also taken
    /// into `nextCap`; once it is revoked, the cache still holds a cap point that should not exist.
    /// Only a call that succeeds and writes to storage can put it in the cache, so this test has to go through the
    /// execution path. The read-only `quotaOf` writes it too, and asking once before and once after the revocation
    /// tells them apart just as well; this test does both.
    function test_revoke_leaves_no_stale_cap_on_execution_path() public {
        _setup(T0 - 10 hours);

        unrig.registerMinter(NEXT_MINTER);
        (, uint40 eff) = _minterAt(1);
        assertTrue(uint256(eff) > T0, "precondition: this entry is not effective yet");
        assertEq(_q(), 70, "precondition: no cap while pending, gives 70");

        // (1) While pending, one successful pass through the execution path: a cache-corrupting implementation writes
        // its cache on this call
        _escrowOk(5);
        (uint96 amt,,) = fund.xBallot(U, 1);
        assertEq(uint256(amt), 5, "precondition: the commit was really recorded, not reverted");

        // (2) Revoke the entry that is not yet effective
        unrig.revokePendingMinter(1);
        (address m2, uint40 e2) = _minterAt(1);
        assertEq(m2, address(0), "precondition: the entry really was revoked");
        assertEq(uint256(e2), 0, "precondition: all zeros");

        // (3) Ask for the allowance again: if (1) left a stale cache, it is capped to 10 here
        uint256 qAfter = _escrowQuota();
        assertEq(qAfter, 70, "after revocation: no stale cache on the execution path either (uncapped)");

        uint256 capped = (uint256(NOW_STAKE) - uint256(OCCUPIED)) / 10;
        assertEq(capped, 10, "precondition: the capped branch would give 10");
        assertTrue(qAfter != capped, "precondition: the two implementations give different answers");
    }

    /// (2) The stored value must be the effective time itself.
    ///
    /// If `nextCap` stores a wrong value (say 0), the first call does not show it: that call returns the freshly
    /// computed `e`, and the error only shows once the cache is actually read. So this test first makes one
    /// successful execution-path call to write the cache, then asks a second time. An implementation that stores 0
    /// falls back to `floorAt` as the cap point on the second call (`T0 − 200h`, when there are no checkpoints yet
    /// ⇒ base 0 ⇒ allowance 0).
    function test_cached_value_is_the_effective_moment() public {
        // The balance must differ before and after the effective time, or the cap would pass either way: register
        // first to get the effective time, then lay down the checkpoints. With `_setup` the balance drops to 400
        // long before the effective time, so `_balBefore(nowTs − 72h)` and `_balBefore(eff)` would be the same
        // number, giving 10 capped or not.
        unrig.registerMinter(NEXT_MINTER);
        (, uint40 eff) = _minterAt(1);
        assertTrue(
            uint256(eff) > T0 + 72 hours, "precondition: eff is late enough that the 3-day lookback is before the drop"
        );

        vm.warp(T0 - 100 hours);
        fund.xCheckpoint(U, uint40(T0 - 100 hours), OLD_BAL); // 1,000
        vm.warp(uint256(eff) - 1 hours);
        fund.xCheckpoint(U, uint40(uint256(eff) - 1 hours), NOW_STAKE); // drops to 400 only 1 hour before eff

        vm.warp(uint256(eff) + 1);
        fund.xSetAcct1(U, NOW_STAKE, uint40(block.timestamp));
        fund.xSetAcct2(U, 1, 0);
        fund.xSetKey(U, 0, uint32(Windows.per(block.timestamp, U0)), OCCUPIED, 0, 1, 0, 0, false);
        assertTrue(
            uint256(Windows.lookback(uint40(block.timestamp))) < uint256(eff) - 1 hours,
            "precondition: the 3-day lookback is before the drop, so the hist side is 1,000 and the cap side is 400"
        );

        // First successful execution-path call: the cache is written here (this call still returns the freshly
        // computed e, so a wrong stored value does not show yet)
        _escrowOk(1);
        (uint96 amt,,) = fund.xBallot(U, 1);
        assertEq(uint256(amt), 1, "precondition: the commit was really recorded, so the cache gets written");

        // Second call reads the cached value. The three implementations give pairwise different answers:
        //   correct (cap point = effective time) → (400 − 300)/10 = 10
        //   uncapped                              → (1000 − 300)/10 = 70
        //   cache stores 0 (cap point falls back to floorAt = T0 − 200h, when there are no checkpoints) → 0
        uint256 q2 = _escrowQuota();
        assertEq(q2, 10, unicode"capped at the effective time: (400 − 300) / 10");
        assertTrue(q2 != 70, "precondition: distinguishable from the uncapped branch");
        assertTrue(q2 != 0, "precondition: also distinguishable from the 'cap point falls back to floorAt' branch");
    }
}
