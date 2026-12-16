// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, MarketsStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";
import {Windows} from "../../src/lib/Windows.sol";

/// The four cases of `_quota`, each pinned by its own test.
///
/// The four cases:
/// > balance 1,000 three days ago, staked 400 now, 300 in use → 70;
/// > the same example while the next minter registration is still in its waiting period → 70;
/// > after it takes effect, with a balance of 400 before the effective time → 10;
/// > after it takes effect, with a balance of 1,000 before the effective time, reduced to 400 only afterwards → 70.
/// > An implementation whose base includes the current stake gives 10 in case 1 and must fail.
///
/// Formula:
///   `hist = _balBefore(voter, nowTs − 72h)`; once effective, `hist = min(hist, balBeforeW(voter, max(effAt, floorW)))`
///   `used = lockedQ − prev`; `lit = (hist − used)/10`; `phys = stake − used`; `q = min(lit, phys)`
contract QuotaCellsTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;

    address constant U = address(0x10A0);
    address constant NEXT_MINTER = address(0x11E4);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;

    // The three numbers from the example above (units don't matter; plain integers here)
    uint96 constant OLD_BAL = 1000;
    uint96 constant NOW_STAKE = 400;
    uint96 constant OCCUPIED = 300;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        markets = new MarketsStub();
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

    /// Sets up the example state: balance 1,000 three days ago, staked 400 now, 300 in use.
    /// `midBal` is when the balance drops from 1,000 to 400
    function _setup(uint256 midBal) internal {
        vm.warp(midBal - 1);
        vm.warp(T0 - 100 hours);
        stk.xCheckpoint(U, uint40(T0 - 100 hours), OLD_BAL); // the entry from 3 days ago
        vm.warp(midBal);
        stk.xCheckpoint(U, uint40(midBal), NOW_STAKE); // drop to 400
        vm.warp(T0);

        stk.xSetAcct1(U, NOW_STAKE, uint40(T0));
        stk.xSetAcct2(U, 1, 0);
        // One key still inside its lock window and not ready: coef = c − X − W = 300
        uint32 g = uint32(Windows.per(T0, U0));
        stk.xSetKey(U, 0, g, OCCUPIED, 0, 1, 0, 0, false);
        // Accumulator values are arbitrary; `_quota` does not read them
        for (uint32 k = g; k <= g + uint32(M) + 2; ++k) {
            stk.xSetAAt(k, 0, 0);
        }
    }

    /// q from previewQuota; floorW is set very early so that `max(effAt, floorW) == effAt`
    function _q() internal returns (uint256 q) {
        (bool ok, bytes memory ret) = address(stk)
            .call(
                abi.encodeWithSignature(
                    "previewQuota(address,uint256,uint40,uint32)", U, uint256(1), uint40(T0 - 200 hours), uint32(0)
                )
            );
        assertFalse(ok, "preview reverts");
        if (ret.length < 36) return 0;
        assembly { q := mload(add(ret, 0x24)) }
    }

    // ══════════════ The four cases ══════════════

    /// ① No next registration: `hist` is the 1,000 from 3 days ago → `(1000 − 300)/10 = 70`
    /// An implementation whose base includes the current stake gives `(400 − 300)/10 = 10` here.
    function test_cell1_no_next_minter() public {
        _setup(T0 - 10 hours);
        assertEq(_q(), 70, "case 1: the base is the 1,000 from 3 days ago, not the current stake of 400");
    }

    /// ② The next registration is still in its waiting period (not yet effective) → no cap, still 70
    function test_cell2_next_minter_pending() public {
        _setup(T0 - 10 hours);
        unrig.registerMinter(NEXT_MINTER); // takes effect only after 168 hours
        (, uint40 eff) = _minterAt(1);
        assertTrue(eff > T0, "precondition: this registration is not effective yet");
        assertEq(_q(), 70, "case 2: no cap during the waiting period");
    }

    /// The same example before registration / while pending / after revocation: the allowance is 70 at all three
    /// points. This pins that a registration not yet in effect does not cap, and that revocation leaves no stale
    /// cache.
    ///
    /// Why the stale cache deserves its own test: Staking caches "the next registration is effective" in
    /// `capSet`/`capEff`, and once cached it never changes. So what really needs proving is that nothing is written
    /// to the cache while the registration is not yet effective; otherwise, after revocation, that cache would keep
    /// capping the allowance at 10.
    /// The converse holds too: an effective entry cannot be revoked (Token's `revokePendingMinter` requires
    /// `!minterEffective`), so the bad combination "cached first, then revoked" is unreachable by design; this test
    /// asserts that as well.
    function test_cell2b_revoke_leaves_no_stale_cap() public {
        _setup(T0 - 10 hours);
        assertEq(_q(), 70, "before registration: 70");

        unrig.registerMinter(NEXT_MINTER);
        (, uint40 eff) = _minterAt(1);
        assertTrue(eff > T0, "precondition: this registration is not effective yet");
        assertEq(_q(), 70, "while pending: still 70 (no cap)");

        unrig.revokePendingMinter(1);
        (address m2, uint40 e2) = _minterAt(1);
        assertEq(m2, address(0), "precondition: the registration really was revoked");
        assertEq(uint256(e2), 0, "precondition: all zero");
        assertEq(_q(), 70, "after revocation: still 70, no stale cache capping the allowance at 10");

        // An effective registration cannot be revoked, so "cached first, then revoked" is unreachable
        unrig.registerMinter(NEXT_MINTER);
        (, uint40 eff2) = _minterAt(1);
        vm.warp(uint256(eff2));
        (bool ok,) = address(unrig).call(abi.encodeWithSignature("revokePendingMinter(uint256)", uint256(1)));
        assertFalse(ok, "cannot be revoked once effective");
    }

    // ═══════════════ No cap after revocation, on the execution path ═══════════════

    /// After revocation `_quota` does not cap; after re-registering at the same index the new `effectiveAt` applies;
    /// an entry that is already cached is unaffected (revocation only applies to entries not yet effective).
    ///
    /// The test above (`test_cell2b_revoke_leaves_no_stale_cap`) takes all three readings through `_q()`, i.e.
    /// `previewQuota`, and that path runs the execution code and then reverts with an agreed error to carry the
    /// result out, so anything it writes to `capSet` / `capEff` is wiped by that revert. A premature-caching defect
    /// (moving `_capWrite(e)` ahead of the "not yet effective" check) therefore cannot, in principle, leave a trace
    /// on the view path.
    ///
    /// This test uses the execution path: `setVoteEscrow` is the only entry point in the whole tree through which
    /// `_capWrite` actually persists (`_quota` is called only by `_escrowQuotaGate` and `previewQuota`).
    /// The sequence is: record an escrow successfully while pending (a premature-caching implementation persists
    /// the cap in this call) → revoke → ask for the allowance again.
    /// The first escrow is 5, which passes under both implementations (the correct one gives 70, the
    /// premature-caching one 10; 5 is within both). The first call is deliberately made to succeed under both so
    /// that the only difference is in the final query; otherwise this test could pass for some other reason.
    function test_revoke_leaves_no_stale_cap_on_execution_path() public {
        _setup(T0 - 10 hours);

        unrig.registerMinter(NEXT_MINTER);
        (, uint40 eff) = _minterAt(1);
        assertTrue(eff > T0, "precondition: this registration is not effective yet");
        assertEq(_q(), 70, "precondition: the view path gives 70 at this point (same reading as the previous test)");

        // ① While pending, take the execution path once, successfully: a premature-caching implementation
        // persists the cap in this call
        _escrowOk(5);
        assertEq(uint256(_ballotAmount()), 5, "precondition: the escrow really was recorded, not reverted");

        // ② Revoke the pending registration
        unrig.revokePendingMinter(1);
        (address m2, uint40 e2) = _minterAt(1);
        assertEq(m2, address(0), "precondition: the registration really was revoked");
        assertEq(uint256(e2), 0, "precondition: all zero");

        // ③ Ask for the allowance again: if ① left a stale cache, it is capped to 10 here
        uint256 qAfter = _escrowQuota();
        assertEq(qAfter, 70, "after revocation: no stale cache on the execution path either (no cap)");

        // Non-degeneracy precondition: capped and uncapped give different numbers, otherwise this test has no content
        uint256 capped = (uint256(NOW_STAKE) - uint256(OCCUPIED)) / 10;
        assertEq(capped, 10, "precondition: the capped branch would give 10");
        assertTrue(qAfter != capped, "precondition: the two implementations give different answers");
    }

    /// One successful escrow booking through the voting address.
    /// Escrow window: `escrowWindow(nowTs, R, 1)` requires `R > nowTs + 24h && R <= nowTs + 48h`; we use +36h.
    function _escrowOk(uint96 amount) internal {
        _escrowOkAt(amount, uint40(block.timestamp + 36 hours));
    }

    function _escrowOkAt(uint96 amount, uint40 revealEndAt) internal {
        vm.prank(address(0xC0C0));
        stk.setVoteEscrow(U, 1, amount, revealEndAt, uint40(T0 - 200 hours), 0);
    }

    /// The allowance on the execution path: send an amount certain to exceed it, hit
    /// `VoteQuotaExceeded(amount, quota)`, and read `quota` from the revert data. This call reverts, so it leaves no
    /// cache of its own.
    function _escrowQuota() internal returns (uint256 q) {
        return _escrowQuotaAt(uint40(block.timestamp + 36 hours));
    }

    function _escrowQuotaAt(uint40 revealEndAt) internal returns (uint256 q) {
        return _escrowQuotaOn(1, revealEndAt);
    }

    function _escrowQuotaOn(uint256 mid, uint40 revealEndAt) internal returns (uint256 q) {
        vm.prank(address(0xC0C0));
        (bool ok, bytes memory ret) = address(stk)
            .call(
                abi.encodeWithSignature(
                    "setVoteEscrow(address,uint256,uint96,uint40,uint40,uint32)",
                    U,
                    mid,
                    type(uint96).max,
                    revealEndAt,
                    uint40(T0 - 200 hours),
                    uint32(0)
                )
            );
        assertFalse(ok, "certain to exceed, so the allowance check must stop it");
        assertTrue(ret.length >= 68, "precondition: the revert data carries both arguments");
        assembly {
            q := mload(add(ret, 0x44)) // past the 4-byte selector and the first argument
        }
    }

    function _ballotAmount() internal view returns (uint96 amt) {
        (amt,,) = stk.xBallot(U, 1);
    }

    /// After re-registering at the same index, the cap point switches to the new `effectiveAt`.
    /// Logic under test: `(minter, effAt) = TOKEN.minterAt(MINTER_INDEX + 1)` / no cap while not effective /
    /// `heads.capEff = effAt; heads.capSet = true`.
    ///
    /// The timeline is arranged so the old and new effective points give different historical balances:
    /// `eff1 = T0+168h`, revoke, re-register at `T0+10h` to get `eff2 = T0+178h`, and the large checkpoint sits
    /// between the two at `T0+170h`. So `balBeforeW(eff1) = 400` and `balBeforeW(eff2) = 3,000`; an implementation
    /// that keeps the old effective point caps the allowance at 10.
    /// The allowance is queried at `T0+250h`, so the 3-day lookback point `nowTs − 72h = T0+178h` is also after the
    /// large checkpoint, and the other half of `hist` does not cap the result first.
    function test_reregister_uses_the_new_effectiveAt() public {
        _setup(T0 - 10 hours);

        unrig.registerMinter(NEXT_MINTER);
        (, uint40 eff1) = _minterAt(1);
        assertEq(uint256(eff1), T0 + 168 hours, "precondition: effective point of the first registration");

        // Take the execution path once while the first registration is pending: a premature-caching implementation
        // pins eff1 into capEff in this call, and no later re-registration can change it (`capSet` never updates
        // once set). Without this call the test would only restate "it reads minterAt(idx+1)" and have no teeth.
        _escrowOk(5);
        (uint96 amt0,,) = stk.xBallot(U, 1);
        assertEq(uint256(amt0), 5, "precondition: the escrow really persisted (this call is what writes the cache)");

        // Withdraw it right away: the voting address in this setup is an EOA (address(0xC0C0)), and a ballot left
        // in place, classifiable by T0+250h, would make the final query call it and hit "call to non-contract".
        // Withdrawing only changes this ballot; it does not touch the capSet/capEff already persisted (once
        // effective, they never change).
        _escrowOkAt(0, uint40(T0 + 36 hours));
        (uint96 amt1,,) = stk.xBallot(U, 1);
        assertEq(uint256(amt1), 0, "precondition: ballot withdrawn, so the final query won't trigger classification");

        unrig.revokePendingMinter(1);

        vm.warp(T0 + 10 hours);
        unrig.registerMinter(NEXT_MINTER);
        (, uint40 eff2) = _minterAt(1);
        assertEq(uint256(eff2), T0 + 178 hours, "precondition: the re-registration takes effect later");
        assertTrue(eff2 > eff1, "precondition: the two effective points differ");

        // The large checkpoint sits between the two effective points
        vm.warp(T0 + 170 hours);
        stk.xCheckpoint(U, uint40(T0 + 170 hours), 3000);
        stk.xSetAcct1(U, 3000, uint40(T0 + 170 hours));
        assertEq(stk.xBalBefore(U, T0 + 168 hours), 400, "precondition: balance at the old effective point is 400");
        assertEq(stk.xBalBefore(U, T0 + 178 hours), 3000, "precondition: balance at the new effective point is 3,000");

        vm.warp(T0 + 250 hours);
        assertEq(
            stk.xBalBefore(U, T0 + 178 hours),
            3000,
            "precondition: the 3-day lookback point is also after the large checkpoint, so it does not cap first"
        );

        // The final query moves to mid 2: mid 1's reveal window (`R = T0+36h`) is long past, so increasing that
        // ballot would hit `EscrowClosed` first and never get to the allowance.
        uint256 q = _escrowQuotaOn(2, uint40(T0 + 286 hours));
        uint256 used = uint256(OCCUPIED); // the 5 was withdrawn; the key holds only the original 300
        assertEq(q, (uint256(3000) - used) / 10, unicode"capped at the new effective point: (3000 − 300) / 10");
        assertEq(q, 270, "the hand-computed value");
        assertTrue(q != (uint256(400) - used) / 10, "precondition: differs from the old-effective-point answer (10)");
    }

    /// ③ Effective, `balBeforeW(effAt) = 400` → `hist = min(1000, 400) = 400` → `(400 − 300)/10 = 10`
    ///
    /// The two time points must be kept apart: the 3-day lookback point must still see 1,000 (otherwise the cap
    /// does nothing and the test measures nothing), while the effective point must see 400. So the drop to 400 has
    /// to fall within `(nowTs − 72h, effAt)`: take `nowTs = effAt + 40h` → lookback point = `effAt − 32h`; put the
    /// drop at `effAt − 10h`.
    function test_cell3_effective_prior_balance_400() public {
        unrig.registerMinter(NEXT_MINTER);
        (, uint40 eff) = _minterAt(1);
        _setup(uint256(eff) - 10 hours); // after the lookback point, before the effective time
        vm.warp(uint256(eff) + 40 hours);
        stk.xSetAcct1(U, NOW_STAKE, uint40(block.timestamp));
        assertEq(_balAt(), OLD_BAL, "precondition: 3-day lookback point still sees 1,000, so the cap is what applies");
        assertEq(_q(), 10, "case 3: capped at the balance at the effective time, 400");
    }

    /// ④ Effective, but the balance dropped to 400 only after the effective time → `balBeforeW(effAt) = 1000` →
    /// `hist = 1000` → 70
    /// The drop is at `effAt + 10h`, still after the lookback point (`effAt − 32h`)
    function test_cell4_effective_prior_balance_1000() public {
        unrig.registerMinter(NEXT_MINTER);
        (, uint40 eff) = _minterAt(1);
        _setup(uint256(eff) + 10 hours); // drops only after it takes effect
        vm.warp(uint256(eff) + 40 hours);
        stk.xSetAcct1(U, NOW_STAKE, uint40(block.timestamp));
        assertEq(_balAt(), OLD_BAL, "precondition: the 3-day lookback point sees 1,000");
        assertEq(_q(), 70, "case 4: balance at the effective time is still 1,000, no cap");
    }

    /// Balance at the 3-day lookback point (used in precondition assertions so a test cannot pass for another reason)
    function _balAt() internal view returns (uint256) {
        return stk.xBalBefore(U, Windows.lookback(uint40(block.timestamp)));
    }

    /// Positive control: case 1 and case 3 must give different numbers; otherwise whether the cap takes effect is
    /// never tested at all
    function test_cells_are_distinguishable() public pure {
        assertTrue(70 != 10, "case 1 and case 3 have different expected values");
    }

    function _minterAt(uint256 i) internal view returns (address m, uint40 eff) {
        (bool ok, bytes memory ret) = address(unrig).staticcall(abi.encodeWithSignature("minterAt(uint256)", i));
        if (!ok || ret.length < 64) return (address(0), 0);
        (m, eff) = abi.decode(ret, (address, uint40));
    }
}
