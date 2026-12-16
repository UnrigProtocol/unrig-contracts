// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Vm} from "../base/Vm.sol";
import {AdminStub, VotingStub, MarketsStub, OutcomeHarness} from "../mocks/SettlementStubs.sol";
import {UmaAdapter} from "../../src/UmaAdapter.sol";
import {WETH9Mock} from "../mocks/WETH9Mock.sol";
import {UmaOOv3Mock} from "../mocks/UmaOOv3Mock.sol";
import {PayIn} from "../../src/interfaces/UnrigTypes.sol";
import {UnauthorizedAdapter} from "../../src/interfaces/UnrigErrors.sol";

/// Wraps "two results delivered back to back in the same transaction" into a single external call.
/// The two callbacks are sequential, not nested, so if any early return fails to clear the reentrancy lock,
/// the second one hits `Reentrant()` and the whole call reverts; that is exactly what this pins.
/// It goes through `callResolvedOn` rather than `resolve` because the duplicate-delivery test fires two callbacks
/// for the same id, and `resolve` has its own settled gate that blocks the second one.
contract Relay {
    UmaOOv3Mock internal immutable OO;
    address internal immutable AD;

    constructor(UmaOOv3Mock oo_, address ad_) {
        OO = oo_;
        AD = ad_;
    }

    function twice(bytes32 idA, bool tA, bytes32 idB, bool tB) external {
        OO.callResolvedOn(AD, idA, tA);
        OO.callResolvedOn(AD, idB, tB);
    }
}

/// `deliverUma`: the five early returns, ignored duplicate delivery, and adapter authorization per request
///
/// Why this group matters: `deliverUma` is the only path by which the outside world writes a result into Outcome,
/// and apart from the adapter check it never reverts. No revert means a mistake goes unnoticed: UMA settles its
/// bonds as usual, and on chain the wrong branch is quietly taken. Each of the five early returns stands for one
/// reason a result must not take effect; mixing up a branch turns a result that should be ignored into finality
/// (or drops a valid one).
///
/// `lineN` in test names and "line N" in messages refer to the numbered rules of `deliverUma`: 1 duplicate
/// ignored, 2 rejected, 4 late, 5 already locked by another path, 6 lock.
///
/// Expected values: state codes are copied from the comment on `UmaState` in `UnrigTypes.sol`; event signatures
/// are written out in full, and topic0 is computed in this file from the signature string, not read from the
/// implementation.
contract OutcomeDeliverTest is TestBase {
    AdminStub admin;
    VotingStub voting;
    MarketsStub markets;
    OutcomeHarness o;
    WETH9Mock weth;
    UmaOOv3Mock oo;
    UmaAdapter adapter;
    Relay relay;

    address constant CREATOR = address(0xC0);
    address constant A = address(0xA1);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant MID = 1;
    uint256 constant MID2 = 2;
    uint256 constant BOND = 0.1 ether;
    uint40 END; // expiry of market 1
    uint40 END2; // market 2 expires 60 hours later, so the two timelines are apart

    // Event signatures written out to compute topic0 (not taken from the implementation's ABI)
    bytes32 constant T_DUP = keccak256("UmaDuplicateIgnored(uint256,uint8)");
    bytes32 constant T_REJ = keccak256("UmaAssertionRejected(uint256,uint8,uint40)");
    bytes32 constant T_LATE = keccak256("UmaLateIgnored(uint256,uint8,uint40)");
    bytes32 constant T_IGN = keccak256("UmaIgnoredLocked(uint256,uint8,uint8,uint40)");
    bytes32 constant T_LOCK = keccak256("UmaResultLocked(uint256,uint8,uint40)");

    function setUp() public {
        vm.warp(T0);
        admin = new AdminStub();
        voting = new VotingStub();
        markets = new MarketsStub();
        o = new OutcomeHarness(address(markets), address(admin), address(voting));
        weth = new WETH9Mock();
        oo = new UmaOOv3Mock();
        oo.setMinimumBond(address(weth), BOND);
        adapter = new UmaAdapter(address(oo), address(weth), address(o), address(markets), "ASSERT_TRUTH", 7200);
        admin.setAdapter(address(adapter));
        relay = new Relay(oo, address(adapter));
        END = uint40(T0 + 1 days);
        END2 = uint40(END + 60 hours);
        markets.setBrief(MID, CREATOR, END, 2, uint40(T0));
        markets.setBrief(MID2, CREATOR, END2, 2, uint40(T0));
        _text(MID);
        _text(MID2);
        vm.deal(address(this), 10 ether);
    }

    function _text(uint256 mid) internal {
        string[] memory labels = new string[](2);
        labels[0] = "Yes";
        labels[1] = "No";
        markets.setText(mid, "Will X happen?", "Resolves YES if X happens before the deadline.", labels);
    }

    /// Starts a request and returns its assertionId
    function _init(uint256 mid, uint8 opt) internal returns (bytes32 id) {
        o.initiateUma{value: BOND}(mid, opt);
        (,,, id) = o.umaRequest(mid, opt);
        assertTrue(id != bytes32(0), "precondition: the request was actually created");
    }

    /// A moment when both markets are inside their own UMA windows [48h, 120h):
    /// off1 = 110h, off2 = 50h. The two timelines are 60 hours apart, which is what makes tests like
    /// "A is late, B is on time" possible.
    function _bothInWindow() internal {
        vm.warp(END + 110 hours);
    }

    // ----- Log helpers (match on topic0 + indexed mid, so the adapter's own events are not picked up) -----

    function _data(Vm.Log[] memory ls, bytes32 t0, uint256 mid) internal pure returns (bytes memory) {
        for (uint256 i = 0; i < ls.length; ++i) {
            if (ls[i].topics.length > 1 && ls[i].topics[0] == t0 && uint256(ls[i].topics[1]) == mid) {
                return ls[i].data;
            }
        }
        revert("event not found");
    }

    function _count(Vm.Log[] memory ls, bytes32 t0) internal pure returns (uint256 c) {
        for (uint256 i = 0; i < ls.length; ++i) {
            if (ls[i].topics.length > 0 && ls[i].topics[0] == t0) ++c;
        }
    }

    function _state(uint256 mid, uint8 opt) internal view returns (uint8 s, uint40 arr) {
        (, s, arr,) = o.umaRequest(mid, opt);
    }

    // =================================================================
    // Duplicate delivery: ignored, and `umaLock` stays byte-identical
    // =================================================================

    /// Event data of a normal lock in `deliverUma`.
    ///
    /// In every other case → `umaLock[mid] = (true, option, nowTs); state = Locked; arrivalAt = nowTs`,
    /// and `emit UmaResultLocked(mid, option, nowTs)`.
    ///
    /// Elsewhere this file only counts `T_LOCK` events (`_count(ls, T_LOCK)`) and never decodes their data;
    /// this test decodes `option` and `lockAt` and checks them, so a wrong value in either cannot go unnoticed.
    function test_line6_locks_at_arrival() public {
        _bothInWindow();
        bytes32 idFree = _init(MID2, 0);

        vm.recordLogs();
        oo.callResolvedOn(address(adapter), idFree, true);
        (uint256 optFree, uint256 lockFree) = abi.decode(_data(vm.getRecordedLogs(), T_LOCK, MID2), (uint256, uint256));
        assertEq(optFree, 0, "option 0");
        assertEq(lockFree, END + 110 hours, "lockAt = U at delivery");

        (uint8 st,, uint8 src, uint40 lockAt) = o.resolution(MID2);
        assertEq(uint256(st), 3, "locked at once: LOCKED");
        assertEq(uint256(src), 2, "source UMA");
        assertEq(uint256(lockAt), uint256(END + 110 hours), "locked at the delivery time");
    }

    /// Pins: `UmaDuplicateIgnored` is emitted, the lock and `arrivalAt` both keep the values from the first
    /// delivery, and the second request in the same transaction locks as usual.
    /// Deleting the three lines of `if (q.state != PENDING)` turns two checks red: `lockAt` and `arrivalAt` would
    /// both be rewritten to 112h.
    /// Why it matters: "once given, it never changes" is the foundation of settlement. UMA can fire the callback for
    /// the same id again and again (re-sent after a chain reorg, replayed by an indexer); if the lock could be
    /// rewritten, finality could be rewritten.
    function test_line1_duplicate_ignored_lock_byte_identical() public {
        _bothInWindow();
        bytes32 idA = _init(MID, 1);
        bytes32 idB = _init(MID2, 0);

        oo.callResolvedOn(address(adapter), idA, true); // first delivery: locks MID
        {
            // Precondition: this test is about "the lock does not change", so first pin that the lock is set
            (uint8 st, uint8 res, uint8 src, uint40 lockAt) = o.resolution(MID);
            assertTrue(st == 3 && res == 1 && src == 2, "line 6: MID locked by UMA on option 1");
            assertEq(uint256(lockAt), END + 110 hours, "lockAt = U at delivery");
        }
        {
            (uint8 s, uint40 arr) = _state(MID, 1);
            assertEq(uint256(s), 2, unicode"PENDING → LOCKED");
            assertEq(uint256(arr), END + 110 hours, "arrivalAt = U at delivery");
        }

        // Move time forward two hours: without the duplicate branch, the repeat delivery would rewrite both lockAt
        // and arrivalAt to 112h
        vm.warp(END + 112 hours);
        vm.recordLogs();
        relay.twice(idA, true, idB, true); // same transaction: duplicate delivery + another request
        Vm.Log[] memory ls = vm.getRecordedLogs();

        assertEq(abi.decode(_data(ls, T_DUP, MID), (uint256)), 1, "UmaDuplicateIgnored option");
        assertEq(_count(ls, T_DUP), 1, "only this one was ignored");
        assertEq(_count(ls, T_LOCK), 1, "only the second request wrote a lock");

        {
            (uint8 st, uint8 res, uint8 src, uint40 lockAt) = o.resolution(MID);
            assertTrue(st == 3 && res == 1 && src == 2, "resolution tuple unchanged after the duplicate");
            assertEq(uint256(lockAt), END + 110 hours, "lockAt byte-identical (not 112h)");
        }
        {
            (uint8 s, uint40 arr) = _state(MID, 1);
            assertEq(uint256(s), 2, "state still LOCKED");
            assertEq(uint256(arr), END + 110 hours, "arrivalAt byte-identical (not 112h)");
        }
        // The second request is handled as usual: after the early return, the reentrancy lock really was cleared
        {
            (uint8 st, uint8 res, uint8 src, uint40 lockAt) = o.resolution(MID2);
            assertTrue(st == 3 && res == 0 && src == 2, "MID2 reaches line 6");
            assertEq(uint256(lockAt), END + 112 hours, "MID2 lockAt = U now");
        }
    }

    // =================================================================
    // Rejected: recorded as REJECTED, no lock written
    // =================================================================

    /// Pins: `truthful == false` takes the rejected branch, `arrivalAt` is recorded, and the predicate is still
    /// resolving (no lock written at all). The second, truthful result in the same call locks as usual: the return
    /// in the rejected branch does not leave the reentrancy lock held.
    function test_line2_rejected_then_second_still_locks() public {
        _bothInWindow();
        bytes32 idA = _init(MID, 1);
        bytes32 idB = _init(MID2, 0);

        vm.recordLogs();
        relay.twice(idA, false, idB, true);
        Vm.Log[] memory ls = vm.getRecordedLogs();

        {
            (uint256 opt, uint256 arr) = abi.decode(_data(ls, T_REJ, MID), (uint256, uint256));
            assertEq(opt, 1, "UmaAssertionRejected option");
            assertEq(arr, END + 110 hours, "arrivalAt = U at delivery");
        }
        assertEq(_count(ls, T_LOCK), 1, "only the second delivery wrote a lock");
        {
            (uint8 s, uint40 arr) = _state(MID, 1);
            assertEq(uint256(s), 3, "REJECTED");
            assertEq(uint256(arr), END + 110 hours, "arrivalAt recorded");
        }
        {
            (uint8 st, uint8 res, uint8 src, uint40 lockAt) = o.resolution(MID);
            assertEq(uint256(st), 2, "rejected writes no lock: predicate still resolving");
            assertTrue(res == 0 && src == 0 && lockAt == 0, "the tuple is all 0 while resolving");
        }
        {
            (uint8 s,) = _state(MID2, 0);
            assertEq(uint256(s), 2, "positive control: the second, truthful result reaches line 6 as usual");
        }
    }

    // =================================================================
    // Late: recorded only
    // =================================================================

    /// Pins: the lateness test uses each market's own `E + 120h`, not some global time.
    /// The two markets are 60 hours apart: at the same moment MID is late and MID2 locks as usual, which pins
    /// "E is taken per mid". Deleting the late branch turns MID's state red (2 LOCKED instead of 4 LATE).
    function test_line4_late_is_per_market_E() public {
        _bothInWindow();
        bytes32 idA = _init(MID, 1);
        bytes32 idB = _init(MID2, 0);

        vm.warp(END + 121 hours); // off1 = 121h ≥ 120h (late); off2 = 61h (still inside the window)
        vm.recordLogs();
        relay.twice(idA, true, idB, true);
        Vm.Log[] memory ls = vm.getRecordedLogs();

        {
            (uint256 opt, uint256 arr) = abi.decode(_data(ls, T_LATE, MID), (uint256, uint256));
            assertEq(opt, 1, "UmaLateIgnored option");
            assertEq(arr, END + 121 hours, "UmaLateIgnored arrivalAt");
        }
        {
            (uint8 s, uint40 arr) = _state(MID, 1);
            assertEq(uint256(s), 4, "LATE");
            assertEq(uint256(arr), END + 121 hours, "arrivalAt");
        }
        {
            (uint8 st,,,) = o.resolution(MID);
            assertEq(uint256(st), 2, "late does not lock; still resolving");
        }
        {
            (uint8 s,) = _state(MID2, 0);
            assertEq(uint256(s), 2, "positive control: at the same moment MID2 is not late and locks as usual");
            (uint8 st,, uint8 src, uint40 lockAt) = o.resolution(MID2);
            assertTrue(st == 3 && src == 2, "MID2 locked by UMA");
            assertEq(uint256(lockAt), END + 121 hours, "MID2 lockAt");
        }
    }

    // =================================================================
    // Already locked by another path: recorded only, with the source in the event
    // =================================================================

    /// Pins: when the local lock comes first, the UMA result is ignored (the source does not flip) and the event's
    /// `source` is 1 LOCAL. MID2 locks as usual in the same call: the return in the already-locked branch also
    /// clears the reentrancy lock.
    function test_line5_ignored_locked_by_local() public {
        vm.warp(END + 100 hours);
        vm.prank(A);
        o.report(MID, 0, PayIn.STABLE); // backup report: deadlineAt = 112h

        _bothInWindow(); // 110h: local not due yet, so the predicate is resolving and a request can be made
        bytes32 idA = _init(MID, 1);
        bytes32 idB = _init(MID2, 0);

        vm.warp(END + 113 hours); // 112h has passed with no challenge → the local lock holds
        {
            (uint8 st, uint8 res, uint8 src,) = o.resolution(MID);
            assertTrue(st == 3 && res == 0 && src == 1, "precondition: MID locked locally on option 0");
        }

        vm.recordLogs();
        relay.twice(idA, true, idB, true);
        Vm.Log[] memory ls = vm.getRecordedLogs();

        {
            (uint256 opt, uint256 src, uint256 arr) = abi.decode(_data(ls, T_IGN, MID), (uint256, uint256, uint256));
            assertEq(opt, 1, "UmaIgnoredLocked option");
            assertEq(src, 1, "source = LOCAL");
            assertEq(arr, END + 113 hours, "arrivalAt");
        }
        {
            (uint8 s,) = _state(MID, 1);
            assertEq(uint256(s), 5, "IGNORED_LOCKED");
            (uint8 st, uint8 res, uint8 src, uint40 lockAt) = o.resolution(MID);
            assertTrue(st == 3 && res == 0 && src == 1, "result is still the local one; the source did not flip");
            assertEq(uint256(lockAt), END + 112 hours, "lockAt is still deadlineAt");
        }
        {
            (uint8 s,) = _state(MID2, 0);
            assertEq(uint256(s), 2, "positive control: MID2 was not locked and reaches line 6 as usual");
        }
    }

    // =================================================================
    // Authorization by the adapter recorded on the request (authorization lives on the request)
    // =================================================================

    /// Pins four things:
    ///  (1) after an adapter switch takes effect, an old request still accepts only the old adapter recorded at the
    ///      time (the new one delivering for it → `UnauthorizedAdapter`);
    ///  (2) the old adapter can still deliver once for its own in-flight request (positive control; otherwise
    ///      "blocked" and "could never deliver" look the same);
    ///  (3) a request started after the switch records the new adapter, and the old adapter delivering for it is
    ///      blocked too;
    ///  (4) a (mid, option) that was never requested (`adapter == 0`) gives `UnauthorizedAdapter` to everyone.
    /// An implementation that checks `ADMIN.umaAdapter()` instead turns (1) and (3) red: in (1) the old adapter is
    /// rejected, in (3) the old adapter can deliver.
    function test_adapter_is_bound_to_the_request_not_to_admin() public {
        _bothInWindow();
        bytes32 idA = _init(MID, 1);
        {
            (address bound,,,) = o.umaRequest(MID, 1);
            assertEq(bound, address(adapter), "the old request records the old adapter");
        }

        // Replace the adapter
        UmaAdapter ad2 = new UmaAdapter(address(oo), address(weth), address(o), address(markets), "ASSERT_TRUTH", 7200);
        admin.setAdapter(address(ad2));
        assertEq(admin.umaAdapter(), address(ad2), "precondition: Admin now returns the new adapter");

        // (1) The new adapter delivering for the old request → blocked
        vm.prank(address(ad2));
        vm.expectRevert(UnauthorizedAdapter.selector);
        o.deliverUma(MID, 1, true);

        // (2) Positive control: the old adapter can still deliver once for its own in-flight request
        oo.callResolvedOn(address(adapter), idA, true);
        {
            (address bound, uint8 s,,) = o.umaRequest(MID, 1);
            assertEq(uint256(s), 2, "old adapter delivered; locked by line 6");
            assertEq(bound, address(adapter), "adapter never changes once written");
        }

        // (3) A request started after the switch records the new adapter; the old adapter delivering for it is blocked
        bytes32 idC = _init(MID2, 0);
        {
            (address bound,,,) = o.umaRequest(MID2, 0);
            assertEq(bound, address(ad2), "the new request records the new adapter");
        }
        vm.prank(address(adapter));
        vm.expectRevert(UnauthorizedAdapter.selector);
        o.deliverUma(MID2, 0, true);
        // Positive control
        oo.callResolvedOn(address(ad2), idC, true);
        {
            (uint8 s,) = _state(MID2, 0);
            assertEq(uint256(s), 2, "the new adapter delivered for its own request");
        }

        // (4) Never requested (MID2, 1): adapter == 0, neither adapter can deliver
        vm.prank(address(adapter));
        vm.expectRevert(UnauthorizedAdapter.selector);
        o.deliverUma(MID2, 1, true);
        vm.prank(address(ad2));
        vm.expectRevert(UnauthorizedAdapter.selector);
        o.deliverUma(MID2, 1, true);
    }

    /// On a request with `adapter == 0`, the adapter check passes for `msg.sender == address(0)` (0 == 0).
    /// The duplicate-delivery check catches this case: `state` is NONE, not PENDING, so only one
    /// `UmaDuplicateIgnored` is emitted and nothing is written. This test pins that the second gate is really there.
    function test_zero_sender_on_never_initiated_is_caught_by_line1() public {
        _bothInWindow();
        vm.recordLogs();
        vm.prank(address(0));
        o.deliverUma(MID, 0, true);
        Vm.Log[] memory ls = vm.getRecordedLogs();
        assertEq(_count(ls, T_DUP), 1, "line 1 catches it and emits UmaDuplicateIgnored");
        (address bound, uint8 s, uint40 arr,) = o.umaRequest(MID, 0);
        assertTrue(bound == address(0) && s == 0 && arr == 0, "request slot not written at all");
        (uint8 st,,,) = o.resolution(MID);
        assertEq(uint256(st), 2, "predicate unchanged");
    }

    // =================================================================
    // `deliverUma` reverts ⇔ msg.sender ≠ the adapter recorded on the request
    // =================================================================

    /// Every sender other than the adapter recorded on the request gets `UnauthorizedAdapter` (the real adapter on a
    /// never-requested pair, a stranger, the creator, the requester itself); a delivery by the recorded adapter with
    /// the same arguments follows as positive control (showing that identity is what is blocked, not some other gate).
    function test_only_the_recorded_adapter_may_deliver() public {
        _bothInWindow();
        bytes32 idA = _init(MID, 1);
        _init(MID2, 0);

        // Never requested (MID, 0): adapter == 0, so not even the real adapter can deliver
        vm.prank(address(adapter));
        vm.expectRevert(UnauthorizedAdapter.selector);
        o.deliverUma(MID, 0, true);

        // A stranger, the creator and the requester all fail
        vm.prank(A);
        vm.expectRevert(UnauthorizedAdapter.selector);
        o.deliverUma(MID, 1, true);
        vm.prank(CREATOR);
        vm.expectRevert(UnauthorizedAdapter.selector);
        o.deliverUma(MID, 1, true);
        vm.expectRevert(UnauthorizedAdapter.selector);
        o.deliverUma(MID, 1, true); // nor this test contract (= the requester)

        // Positive control: same arguments, delivered by the adapter recorded on the request → succeeds
        oo.callResolvedOn(address(adapter), idA, true);
        (uint8 s,) = _state(MID, 1);
        assertEq(uint256(s), 2, "positive control: the recorded adapter delivers successfully");
    }
}
