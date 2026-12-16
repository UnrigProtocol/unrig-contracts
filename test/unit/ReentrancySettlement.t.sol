// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, VotingStub, ConverterStub, SettlementHarness} from "../mocks/SettlementStubs.sol";
import {Outcome} from "../../src/Outcome.sol";
import {
    PayOut,
    ClaimItem,
    ItemResult,
    Receipt,
    SettleInputs,
    ClaimInputs,
    SettleOrder,
    Debit,
    InputKind
} from "../../src/interfaces/UnrigTypes.sol";
import {Windows} from "../../src/lib/Windows.sol";

/// Settlement reentrancy lock: the "it blocks" direction, plus the switch table.
///
/// These tests pin down that the lock actually blocks re-entry, not that the lock slot constant is right (that test
/// is in `LockSlots.t.sol`).
///
/// How re-entry under the lock is produced: both locked Settlement entry points end with a write call to `MARKETS`
/// (`settle` → `applySettlement`, `claim` → `applySettlement` + `payClaims`). On a real deployment untrusted code
/// runs in the last step of `payClaims` (the USDC proxy inside Converter, a native-ETH recipient's `receive`), so
/// the probe sits at the `MARKETS` address: it is the only address Settlement calls while holding the lock, and so
/// the only place a callback can come from. The probe does not revert: it records the second call's result in
/// storage so the outer call can complete, and only then can we check that the lock worked and blocked only the
/// inner call.
///
/// In every test the second call is one that would certainly succeed without the lock (another market that is
/// unsettled and ready to settle); otherwise asserting "it failed" says nothing. Every assertion compares against
/// the full `Reentrant()` selector.
contract ReentrancySettlementTest is TestBase {
    AdminStub admin;
    VotingStub voting;
    ConverterStub conv;
    ReenterMarkets markets;
    Outcome outcome;
    SettlementHarness s;

    address constant CREATOR = address(0xC0);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant MID = 1;
    uint256 constant MID2 = 2;
    uint40 END;

    bytes4 constant E_REENTRANT = bytes4(keccak256("Reentrant()"));
    bytes4 constant E_ALREADY = bytes4(keccak256("AlreadySettled(uint256)"));
    bytes4 constant E_NOT_FOUND = bytes4(keccak256("MarketNotFound(uint256)"));
    bytes4 constant E_BAD_ITEM = bytes4(keccak256("InvalidClaimItem(uint256)"));
    bytes4 constant E_NOTHING = bytes4(keccak256("NothingToClaim()"));

    function setUp() public {
        vm.warp(T0);
        admin = new AdminStub();
        voting = new VotingStub();
        conv = new ConverterStub();
        markets = new ReenterMarkets();
        outcome = new Outcome(address(markets), address(admin), address(voting));
        s = new SettlementHarness(address(markets), address(outcome), address(admin), address(conv));
        markets.setTarget(address(s));

        END = uint40(T0 + 1 days);
        markets.setBrief(MID, CREATOR, END, 3, uint40(T0));
        markets.setBrief(MID2, CREATOR, END, 3, uint40(T0));
        markets.setSettleInputs(MID, _inputs());
        markets.setSettleInputs(MID2, _inputs());
        _setPositionWin(MID);
        _setPositionWin(MID2);
    }

    // ----- Fixture (same numbers as `Settlement.t.sol`; these tests only care about control flow) -----

    function _inputs() internal pure returns (SettleInputs memory i) {
        i.n = 3;
        i.totalPrincipal = 3000e18;
        i.penaltyPool = 100e18;
        i.reserved = 31000e18;
        i.bondEntries = 1;
        i.wPrincipal = 1000e18;
        i.wWeight = 5e36;
        i.wBucket = 10000e18;
        i.finalizedReady = true;
    }

    function _setPositionWin(uint256 mid) internal {
        ClaimInputs memory c;
        c.creator = CREATOR;
        c.n = 3;
        c.posPrincipal = 400e18;
        c.posWeight = 2e36;
        markets.setClaimInputs(mid, uint8(InputKind.POSITION_WIN), c);
    }

    /// Move both markets to "governance has decided, ready to settle": the second call must be one that would
    /// certainly succeed without the lock
    function _lockBothByGov() internal {
        vm.warp(END + Windows.B168);
        voting.setTally(MID, 10, false, 1);
        voting.setTally(MID2, 10, false, 1);
    }

    function _out() internal pure returns (PayOut memory) {
        return PayOut(false, false);
    }

    function _positionItem(uint256 mid) internal pure returns (ClaimItem[] memory it) {
        it = new ClaimItem[](1);
        it[0] = ClaimItem(0, mid, 0, 0);
    }

    function _settleData(uint256 mid) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("settle(uint256)", mid);
    }

    function _claimData(uint256 mid) internal pure returns (bytes memory) {
        ClaimItem[] memory it = _positionItem(mid);
        return abi.encodeWithSignature("claim((uint8,uint256,uint256,uint256)[],(bool,bool))", it, _out());
    }

    /// Every test runs these three checks: the probe did call back, the second call was blocked, and what blocked
    /// it was the reentrancy lock, not some other guard
    function _assertBlockedByLock(string memory why) internal view {
        assertTrue(
            markets.tried(),
            string.concat(why, ": precondition: the probe did call back once (otherwise this test is empty)")
        );
        assertFalse(markets.reentryOk(), string.concat(why, ": second call was blocked"));
        assertEq(
            markets.reentrySel(),
            E_REENTRANT,
            string.concat(why, ": blocked by the reentrancy lock, not by another guard")
        );
    }

    // ════════════════ 1. The lock blocks re-entry ════════════════

    /// `settle` → `applySettlement` calls back `settle(another market)`.
    /// The second market is fully settleable at this point (governance has decided, not yet settled), so without
    /// the lock it would certainly succeed.
    /// Remove the `nonReentrant` on `Settlement.settle` and this test fails (`reentryOk` becomes true).
    function test_reentry_into_settle_is_blocked() public {
        _lockBothByGov();
        markets.armOnApply(_settleData(MID2));

        s.settle(MID); // the outer call completes normally

        _assertBlockedByLock("settle re-entering settle");
        assertTrue(markets.applied(MID), "outer call wrote its state normally (the lock blocked only the inner call)");
        (, bool settled,) = s.record(MID);
        assertTrue(settled, "outer market is settled");
        (, bool settled2,) = s.record(MID2);
        assertFalse(settled2, "the blocked call wrote nothing at all");

        // Positive control: with the probe disarmed, the same second call sent on its own must succeed,
        // showing that what blocked it above was the lock, not "this market cannot be settled anyway"
        markets.disarm();
        s.settle(MID2);
        (, settled2,) = s.record(MID2);
        assertTrue(settled2, "positive control: without the lock in the way, this call succeeds");
    }

    /// `claim` → `payClaims` calls back `claim`. On a real deployment this is exactly where a native-ETH
    /// recipient's `receive` runs.
    /// Remove the `nonReentrant` on `Settlement.claim` and this test fails.
    function test_reentry_into_claim_is_blocked() public {
        _lockBothByGov();
        markets.armOnPay(_claimData(MID2));

        (ItemResult[] memory res, Receipt memory rc) = s.claim(_positionItem(MID), _out());

        _assertBlockedByLock("claim re-entering claim");
        assertEq(uint256(res[0].status), 0, "outer item paid normally (PAID)");
        assertEq(rc.stableTotal, 1114e18, unicode"outer paid once (principal 400 + distributable 1785 × 2/5 = 714)");
        assertEq(markets.payCalls(), 1, "payClaims called exactly once");
        assertEq(uint256(s.claimedOf(MID2, address(markets))), 0, "blocked call set no claimed bit");
    }

    /// Both entry points share the same lock: calling back `settle` from inside `claim` also gets `Reentrant()`.
    /// An implementation with a separate lock per entry point fails this test.
    function test_one_lock_shared_by_both_entries() public {
        _lockBothByGov();
        markets.armOnPay(_settleData(MID2));

        s.claim(_positionItem(MID), _out());

        _assertBlockedByLock("claim re-entering settle");
        (, bool settled2,) = s.record(MID2);
        assertFalse(settled2, "the cross-entry second call is blocked by the same lock");

        markets.disarm();
        s.settle(MID2); // positive control
        (, settled2,) = s.record(MID2);
        assertTrue(settled2, "positive control: this call succeeds on its own");
    }

    /// The lock must also take precedence over `AlreadySettled`: the callback targets the outer market itself,
    /// which is already being settled. Sent outside the lock this call gets `AlreadySettled(mid)`; inside the lock
    /// it must get `Reentrant()`.
    function test_lock_precedes_already_settled() public {
        _lockBothByGov();
        markets.armOnPay(_settleData(MID)); // claim lazily settles MID, so by payClaims it is already settled

        s.claim(_positionItem(MID), _out());

        _assertBlockedByLock("lock before AlreadySettled");

        markets.disarm();
        (bool ok, bytes4 sel) = _call(_settleData(MID));
        assertFalse(ok, "positive control: settling an already settled market reverts");
        assertEq(sel, E_ALREADY, "positive control: outside the lock the error is AlreadySettled");
    }

    // ════════════════ 2. Both locked entry points succeed in the same transaction ════════════════

    /// A contract wallet calls `settle` on one market and then `claim` on another in the same transaction; both
    /// must succeed (the lock is cleared when the first call returns).
    /// Replace the modifier with a hand-written set/clear in the function body that misses the clear before some
    /// `return`, and this test fails on the second call.
    function test_settle_then_claim_in_one_tx() public {
        _lockBothByGov();
        TwoEntryWallet w = new TwoEntryWallet();
        ClaimItem[] memory it = _positionItem(MID);
        w.run(address(s), MID2, it, _out());

        assertTrue(w.firstOk(), "first call (settle) succeeds");
        assertTrue(w.secondOk(), "second call (claim) in the same tx also succeeds (lock cleared)");
        (, bool settled2,) = s.record(MID2);
        assertTrue(settled2, "the first call really wrote its state");
        assertEq(uint256(s.claimedOf(MID, address(w))), 1, "the second call really claimed (bit 1)");
    }

    /// The reverse order must hold too: `claim` first, then `settle` (`claim` also makes an extra round trip into
    /// Markets)
    function test_claim_then_settle_in_one_tx() public {
        _lockBothByGov();
        TwoEntryWallet w = new TwoEntryWallet();
        ClaimItem[] memory it = _positionItem(MID);
        w.runReverse(address(s), MID2, it, _out());

        assertTrue(w.firstOk() && w.secondOk(), "both calls succeed in reverse order too");
    }

    /// The `Reentrant()` selector is the hex literal `0xed3ba6a6` in each contract's inline assembly.
    /// This test fails if the constant drifts: the `Converter` / `Markets` locks `mstore` that number directly.
    function test_reentrant_selector_literal() public pure {
        assertEq(uint256(uint32(E_REENTRANT)), 0xed3ba6a6, "Reentrant() selector = 0xed3ba6a6");
    }

    // ════════════════ 3. Switch table, column by column ════════════════
    //
    // | Entry point    | Per-market betting halt | Stop new markets   |
    // | `settle`       | allowed (not read)      | allowed (not read) |
    // | `claim`        | allowed                 | allowed            |
    // | `previewClaim` | allowed                 | allowed            |
    //
    // On the Settlement side every entry is "allowed": `settle` / `claim` / `previewClaim` never read any Admin
    // switch, and `..._never_reads_any_switch_gate` below pins that down.

    function _call(bytes memory data) internal returns (bool ok, bytes4 sel) {
        bytes memory ret;
        (ok, ret) = address(s).call(data);
        if (ret.length >= 4) {
            sel = bytes4(ret[0]) | (bytes4(ret[1]) >> 8) | (bytes4(ret[2]) >> 16) | (bytes4(ret[3]) >> 24);
        }
    }

    /// Column 1: normal state, both entry points allowed (positive control: without this column, the "blocked"
    /// assertions below could be failing for some other reason)
    function test_column_normal() public {
        _lockBothByGov();
        (bool ok,) = _call(_settleData(MID));
        assertTrue(ok, "normal state: settle allowed");
        (ok,) = _call(_claimData(MID));
        assertTrue(ok, "normal state: claim allowed");
    }

    /// The three business errors are each reported as themselves.
    ///
    /// What this test measures: the three error names can be told apart, not just "it reverts anyway".
    function test_business_errors_each_reported() public {
        _lockBothByGov();
        s.settle(MID); // settle MID first to get an "already settled" market

        ClaimItem[] memory bad = new ClaimItem[](1);
        bad[0] = ClaimItem(5, MID, 0, 0); // kind out of range (0–4 are valid)

        (bool ok, bytes4 sel) = _call(_settleData(MID));
        assertFalse(ok, "4");
        assertEq(sel, E_ALREADY, "positive control: AlreadySettled");
        (ok, sel) = _call(_settleData(9));
        assertFalse(ok, "5");
        assertEq(sel, E_NOT_FOUND, "positive control: MarketNotFound");
        (ok, sel) = _call(abi.encodeWithSignature("claim((uint8,uint256,uint256,uint256)[],(bool,bool))", bad, _out()));
        assertFalse(ok, "6");
        assertEq(sel, E_BAD_ITEM, "positive control: InvalidClaimItem");
    }

    /// How the "allowed (not read)" entries of the switch table are asserted: swap in an Admin probe whose
    /// `betGate` / `createGate` / `gate` revert as soon as they are called, and run both entry points and the
    /// preview once. If they all go through ⇒ none of these three Settlement paths read a single switch.
    function test_settlement_never_reads_any_switch_gate() public {
        GateOnlyAdmin ga = new GateOnlyAdmin();
        ReenterMarkets m2 = new ReenterMarkets();
        Outcome o2 = new Outcome(address(m2), address(ga), address(voting));
        SettlementHarness s2 = new SettlementHarness(address(m2), address(o2), address(ga), address(conv));
        m2.setTarget(address(s2));
        m2.setBrief(MID, CREATOR, END, 3, uint40(T0));
        m2.setSettleInputs(MID, _inputs());
        ClaimInputs memory c;
        c.creator = CREATOR;
        c.n = 3;
        c.posPrincipal = 400e18;
        c.posWeight = 2e36;
        m2.setClaimInputs(MID, 0, c);
        vm.warp(END + Windows.B168);
        voting.setTally(MID, 10, false, 1);

        m2.setBrief(MID2, CREATOR, END, 3, uint40(T0));
        m2.setSettleInputs(MID2, _inputs());
        voting.setTally(MID2, 10, false, 1);

        s2.settle(MID);
        ClaimItem[] memory it = _positionItem(MID);
        s2.claim(it, _out());
        s2.previewClaim(address(this), it, _out());
        // Reaching this point shows none of the three paths touched `betGate` / `createGate` / `gate`; touching one
        // would have hit the probe's revert.

        // Wiring control (same test): the probe really is the Admin this Settlement uses.
        // Without this, a probe that was never wired in would let the three calls above "succeed" anyway and the
        // test would be empty.
        assertEq(s2.ADMIN(), address(ga), "precondition: the Settlement under test uses this probe");
        // Probe control: the probe really reverts on selectors it does not implement. If it accepted everything,
        // the three calls above would still "succeed" and would not show that Settlement reads nothing else.
        (bool okProbe,) = address(ga).call(abi.encodeWithSignature("newMarketsStopped()"));
        assertFalse(okProbe, "precondition: the probe reverts on unimplemented selectors");
    }

    /// "Allowed" does not mean "always succeeds": a batch that is all already claimed still gets `NothingToClaim`;
    /// that is a business rule, not a switch.
    function test_open_is_not_the_same_as_success() public {
        _lockBothByGov();
        s.claim(_positionItem(MID), _out());
        (bool ok, bytes4 sel) = _call(_claimData(MID));
        assertFalse(ok, "all already claimed: this call does revert");
        assertEq(sel, E_NOTHING, "but with the business error NothingToClaim, not a switch");
    }
}

// ══════════════════════ Probe and wallet ══════════════════════

/// Reentrancy probe at the `MARKETS` address.
///
/// It implements the whole Markets surface that Settlement calls (`brief` / `settleInputs` / `claimInputs` /
/// `applySettlement` / `payClaims`), plus a switch for where to call back and with what.
///
/// Not reverting is deliberate: after the lock blocks the second call, the outer call must be able to complete so
/// we can check that the lock worked and blocked only the inner call. The second call's result is stored for the
/// tests to read.
contract ReenterMarkets {
    struct B {
        address creator;
        uint40 endTime;
        uint8 n;
        uint40 startTime;
    }

    mapping(uint256 => B) internal briefs;
    mapping(uint256 => SettleInputs) internal si;
    mapping(uint256 => mapping(uint8 => ClaimInputs)) internal ci;
    mapping(uint256 => bool) public applied;
    uint256 public payCalls;

    address public target; // the Settlement under test
    uint8 public at; // 0 no callback / 1 inside applySettlement / 2 inside payClaims
    bytes internal payload;

    bool public tried;
    bool public reentryOk;
    bytes4 public reentrySel;

    // ----- Setup -----
    function setTarget(address t) external {
        target = t;
    }

    function setBrief(uint256 mid, address creator, uint40 endTime, uint8 n, uint40 startTime) external {
        briefs[mid] = B(creator, endTime, n, startTime);
    }

    function setSettleInputs(uint256 mid, SettleInputs calldata x) external {
        si[mid] = x;
    }

    function setClaimInputs(uint256 mid, uint8 kind, ClaimInputs calldata c) external {
        ci[mid][kind] = c;
    }

    function armOnApply(bytes calldata data) external {
        at = 1;
        payload = data;
        _reset();
    }

    function armOnPay(bytes calldata data) external {
        at = 2;
        payload = data;
        _reset();
    }

    function disarm() external {
        at = 0;
    }

    function _reset() internal {
        tried = false;
        reentryOk = false;
        reentrySel = bytes4(0);
    }

    // ----- Markets surface used by Settlement -----
    function brief(uint256 mid) external view returns (address, uint40, uint8, uint40) {
        B storage b = briefs[mid];
        return (b.creator, b.endTime, b.n, b.startTime);
    }

    function settleInputs(uint256 mid, uint8) external view returns (SettleInputs memory) {
        return si[mid];
    }

    function claimInputs(uint256 mid, address, uint8 kind, uint8, uint32) external view returns (ClaimInputs memory) {
        return ci[mid][kind];
    }

    function applySettlement(uint256 mid, SettleOrder calldata) external {
        applied[mid] = true;
        if (at == 1) _reenter();
    }

    function payClaims(address, Debit[] calldata debits, PayOut calldata out) external returns (Receipt memory r) {
        ++payCalls;
        for (uint256 i = 0; i < debits.length; ++i) {
            if (debits[i].role >= 7) r.unrigTotal += debits[i].amount;
            else r.stableTotal += debits[i].amount;
        }
        if (out.convertStable && r.stableTotal > 0) {
            r.usdcOut = r.stableTotal / 1e12;
            r.stableDust = r.stableTotal % 1e12;
        }
        if (at == 2) _reenter();
    }

    /// Calls back once, and only once (the second call does not nest further); stores the result
    function _reenter() internal {
        if (tried) return;
        tried = true;
        (bool ok, bytes memory e) = target.call(payload);
        reentryOk = ok;
        if (e.length >= 4) {
            reentrySel = bytes4(e[0]) | (bytes4(e[1]) >> 8) | (bytes4(e[2]) >> 16) | (bytes4(e[3]) >> 24);
        }
    }
}

/// Calls the two locked external entry points one after the other in the same transaction
contract TwoEntryWallet {
    bool public firstOk;
    bool public secondOk;

    function run(address s, uint256 settleMid, ClaimItem[] calldata items, PayOut calldata out) external {
        (firstOk,) = s.call(abi.encodeWithSignature("settle(uint256)", settleMid));
        require(firstOk, "first settle");
        (secondOk,) =
            s.call(abi.encodeWithSignature("claim((uint8,uint256,uint256,uint256)[],(bool,bool))", items, out));
        require(secondOk, "second claim in same tx");
    }

    function runReverse(address s, uint256 settleMid, ClaimItem[] calldata items, PayOut calldata out) external {
        (firstOk,) = s.call(abi.encodeWithSignature("claim((uint8,uint256,uint256,uint256)[],(bool,bool))", items, out));
        require(firstOk, "first claim");
        (secondOk,) = s.call(abi.encodeWithSignature("settle(uint256)", settleMid));
        require(secondOk, "second settle in same tx");
    }
}

/// Implements only `promoterId()` / `umaAdapter()`; every other selector reverts.
/// Used to prove the "allowed (not read)" entries of the switch table.
contract GateOnlyAdmin {
    function promoterId(address) external pure returns (uint32) {
        return 0;
    }

    function umaAdapter() external view returns (address) {
        return address(this);
    }

    fallback() external payable {
        revert("admin probe: unexpected selector");
    }
}
