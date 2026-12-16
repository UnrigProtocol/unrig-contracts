// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, VotingStub, MarketsStub, OutcomeHarness} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {Outcome} from "../../src/Outcome.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {PayIn} from "../../src/interfaces/UnrigTypes.sol";
import {LocalInfo} from "../../src/interfaces/LensTypes.sol";

/// # Three-point boundaries of the three WP Ch.4 time gates
///
/// ## Where the expected values come from (not from the implementation)
/// The six endpoints are decimal constants hard-coded in this file from the whitepaper (`WP_H12 … WP_H168`).
/// There is no `import {Windows}`, and nothing is read back from `Outcome` (`H108`, `H120` and the like):
///   · hour 108 after expiry is the settlement deadline, the cutoff for submitting a result that can trigger
///     settlement; a result submitted before it gets a 12-hour verification window
///     (WP Ch.4, "Rules for Triggering Settlement");
///   · UMA arbitration runs from hour 48 to hour 120; a callback after hour 120 is rejected, and community
///     governance is the only path to finality after that (WP Ch.4, "2. UMA External Arbitration (48 – 120 hours)");
///   · after hour 120, neither local reporting nor UMA can start a new request
///     (WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)");
///   · hours 120 to 168 are Community Sovereign Voting: hours 120 to 144 are the commit phase and 144 to 168 the
///     reveal phase; if no path has produced a final result by hour 168, the market goes to governance failure
///     settlement (WP Ch.4, "Timeline Overview").
/// The status codes are copied from the enum comments in `UnrigTypes.sol` and are also written as decimal constants
/// here, rather than importing the enums and casting with `uint8(...)`.
///
/// ## Why the whole chapter matters (WP Ch.4)
/// The chapter's time points interlock: `108 + 12 = 120`, so the verification window of the last report before the
/// settlement deadline expires exactly at the UMA callback cutoff, and both ends of the 48 to 120 overlap of the two
/// tracks (WP Ch.4, "3. Parallel Tracks and Mutual Exclusion") line up with the UMA window and the hour-120 cutoff.
/// The two immutables `H108` / `H120` alone do not show this, so the two P0 tests write it down as precondition
/// assertions (on their own they would pass either way).
///
/// ## One assertion per test
/// A defective implementation fails at the first assertion and the rest never runs, so each `test_` carries one
/// assertion that catches the defect. "Should have been rejected but was not" cases are always written as two tests:
/// a low-level call with an assertion on the selector value, and a state assertion. No bare `vm.expectRevert()`
/// (a bare expectRevert does not pin the error).
///
/// ## Positive controls
/// Each gate's X−1 (or a point inside the window) has its own test, so a failure at the boundary can be told apart
/// from the whole path being broken.

// ───── Minimal UMA adapter stub (only so the UMA initiation window gate is reached; feeds no expected value) ─────
contract AdapterStub {
    uint256 public calls;

    function submit(uint256 mid, uint8 option, uint8, address) external payable returns (bytes32) {
        ++calls;
        return keccak256(abi.encode(mid, option, calls));
    }
}

// ═════════════════════════════════════════════════════════════════════════
// Part 1: the three time gates in Outcome
// ═════════════════════════════════════════════════════════════════════════
contract OutcomeWindowEdgesTest is TestBase {
    AdminStub admin;
    VotingStub voting;
    MarketsStub markets;
    OutcomeHarness o;
    AdapterStub adp;

    address constant CREATOR = address(0xC0);
    address constant A = address(0xA1);
    address constant B = address(0xB2);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant MID = 1;
    uint40 END;

    // ───── The six WP Ch.4 endpoints, all measured from market expiry (WP Ch.4, "Detailed Mechanism") ─────
    // WP Ch.4, "Creator Exclusive Reporting Period (0 – 12 hours)"; WP Ch.4, "Timeline Overview"
    uint256 constant WP_H12 = 12 hours;
    // WP Ch.4, "2. UMA External Arbitration (48 – 120 hours)"; WP Ch.4, "Timeline Overview"
    uint256 constant WP_H48 = 48 hours;
    uint256 constant WP_H108 = 108 hours; // WP Ch.4, "Rules for Triggering Settlement"; WP Ch.4, "Timeline Overview"
    // WP Ch.4, "2. UMA External Arbitration (48 – 120 hours)";
    // WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)"; WP Ch.4, "Timeline Overview"
    uint256 constant WP_H120 = 120 hours;
    uint256 constant WP_H144 = 144 hours; // WP Ch.4, "Timeline Overview" (commit / reveal boundary)
    uint256 constant WP_H168 = 168 hours; // WP Ch.4, "Timeline Overview"

    // ───── Status codes (from the enum comments in UnrigTypes.sol; written as constants, enums not imported) ─────
    uint8 constant ST_RESOLVING = 2;
    uint8 constant ST_LOCKED = 3;
    uint8 constant ST_GOV_FAILED = 4;
    uint8 constant SRC_UMA = 2;
    uint8 constant SRC_GOV = 3;
    uint8 constant UMA_NONE = 0;
    uint8 constant UMA_PENDING = 1;
    uint8 constant UMA_LOCKED = 2;
    uint8 constant UMA_LATE = 4;

    // Error selectors are always computed from the signature string (see `_want`); no error types are imported
    // from `src/`.

    function setUp() public {
        vm.warp(T0);
        admin = new AdminStub();
        voting = new VotingStub();
        markets = new MarketsStub();
        o = new OutcomeHarness(address(markets), address(admin), address(voting));
        adp = new AdapterStub();
        admin.setAdapter(address(adp));
        END = uint40(T0 + 1 days);
        markets.setBrief(MID, CREATOR, END, 2, uint40(T0)); // n = 2 → options 0 and 1, Void = 2
        vm.deal(address(this), 10 ether);
    }

    // ───── Helpers ─────

    function _off(uint256 secondsAfterEnd) internal {
        vm.warp(uint256(END) + secondsAfterEnd);
    }

    /// Returns the selector in the revert data as a uint32, so a failing assertion prints the actual and expected
    /// values, not just the message (a bytes4 is implicitly converted to bytes32, and that TestBase overload prints
    /// no numbers).
    function _sel(bytes memory r) internal pure returns (uint256) {
        if (r.length < 4) return 0;
        bytes4 s = bytes4(r[0]) | (bytes4(r[1]) >> 8) | (bytes4(r[2]) >> 16) | (bytes4(r[3]) >> 24);
        return uint256(uint32(s));
    }

    /// Error signature → expected selector (uint32), computed from the signature string
    function _want(string memory sig) internal pure returns (uint256) {
        return uint256(uint32(bytes4(keccak256(bytes(sig)))));
    }

    function _report(address who, uint8 option) internal returns (bool ok, uint256 sel) {
        vm.prank(who);
        bytes memory ret;
        (ok, ret) =
            address(o).call(abi.encodeWithSignature("report(uint256,uint8,uint8)", MID, option, uint8(PayIn.STABLE)));
        sel = _sel(ret);
    }

    function _challenge(address who, uint8 option) internal returns (bool ok, uint256 sel) {
        vm.prank(who);
        bytes memory ret;
        (ok, ret) = address(o)
            .call(abi.encodeWithSignature("challenge(uint256,uint8,uint8)", MID, option, uint8(PayIn.STABLE)));
        sel = _sel(ret);
    }

    function _closingChallenge(address who, uint8 option) internal returns (bool ok, uint256 sel) {
        vm.prank(who);
        bytes memory ret;
        (ok, ret) = address(o)
            .call(abi.encodeWithSignature("closingChallenge(uint256,uint8,uint8)", MID, option, uint8(PayIn.STABLE)));
        sel = _sel(ret);
    }

    function _initUma(address who, uint8 option) internal returns (bool ok, uint256 sel) {
        vm.prank(who);
        bytes memory ret;
        (ok, ret) = address(o).call(abi.encodeWithSignature("initiateUma(uint256,uint8)", MID, option));
        sel = _sel(ret);
    }

    function _umaState(uint8 option) internal view returns (uint8 st, address adapter) {
        (address ad, uint8 s,,) = o.umaRequest(MID, option);
        return (s, ad);
    }

    // ═════════════════════════════════════════════════════════════════
    // P0 preconditions: how the WP Ch.4 time points interlock (these would pass either way)
    // ═════════════════════════════════════════════════════════════════

    /// 108 (settlement deadline) + 12 (verification window) == 120 (UMA callback cutoff, end of new requests): the
    /// verification window of the last report before the settlement deadline expires exactly at the UMA callback
    /// cutoff. WP Ch.4, "Rules for Triggering Settlement"; WP Ch.4, "2. UMA External Arbitration (48 – 120 hours)";
    /// WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)".
    function test_108_plus_12_lands_exactly_on_120() public pure {
        assertEq(WP_H108 + WP_H12, WP_H120, "settlement deadline + verification window == UMA cutoff");
    }

    /// The three points 120 → 144 → 168, two phases of 24 hours each (WP Ch.4, "Timeline Overview").
    function test_commit_and_reveal_are_24h_each() public pure {
        assertEq(WP_H144 - WP_H120, 24 hours, "commit phase is 24 hours");
        assertEq(WP_H168 - WP_H144, 24 hours, "reveal phase is 24 hours");
    }

    // ═════════════════════════════════════════════════════════════════
    // A. Report window upper bound, 108h (WP Ch.4, "Rules for Triggering Settlement"; WP Ch.4, "Timeline Overview")
    // ═════════════════════════════════════════════════════════════════

    /// X−1, positive control: a backup report at 107:59:59 must be accepted and must start a 12-hour verification
    /// window (WP Ch.4, "Backup Reporting Period (12 – 108 hours)"; WP Ch.4, "Rules for Triggering Settlement").
    function test_backup_report_one_second_before_108_is_accepted() public {
        _off(WP_H108 - 1);
        (bool ok,) = _report(A, 0);
        assertTrue(ok, "a backup report before hour 108 must be accepted");
        LocalInfo memory L = o.localView(MID);
        assertEq(
            uint256(L.deadlineAt),
            uint256(END) + WP_H108 - 1 + WP_H12,
            "verification window = submission time + 12 hours"
        );
    }

    /// X: at exactly hour 108, a first report must be rejected with `ReportWindowClosed`
    /// (WP Ch.4, "Rules for Triggering Settlement"). Without the report window's
    /// `else { revert ReportWindowClosed(); }` branch, this fails as `0x00000000 != ReportWindowClosed()`.
    function test_report_at_exactly_108_is_rejected_with_ReportWindowClosed() public {
        _off(WP_H108);
        (, uint256 sel) = _report(A, 0);
        assertEq(sel, _want("ReportWindowClosed()"), "no reports are accepted from hour 108 on");
    }

    /// State side of X: the rejected call must not write a single byte to `local`
    /// (WP Ch.4, "Rules for Triggering Settlement"). An implementation that lets the report through here fails
    /// with `hasReport == true` (it writes `local[mid]`, it just pulls no bond).
    function test_report_at_exactly_108_writes_no_local_record() public {
        _off(WP_H108);
        _report(A, 0);
        LocalInfo memory L = o.localView(MID);
        assertFalse(L.hasReport, "a report after the deadline must not become the published result");
    }

    /// X+1: 108:00:01 is rejected too (tells an off-by-one boundary apart from a missing gate).
    function test_report_one_second_after_108_is_rejected() public {
        _off(WP_H108 + 1);
        (, uint256 sel) = _report(A, 0);
        assertEq(sel, _want("ReportWindowClosed()"), "rejected once past the deadline");
    }

    /// Deep in the Closing Challenge Period, at hour 119: a closing challenge with a bond is still possible here, but
    /// the report window closed long ago (WP Ch.4, "Closing Challenge Period (108 – 120 hours)"). An implementation
    /// without the hour-108 gate turns this closing-challenge stance into a report that starts a 12-hour verification
    /// window and can trigger settlement directly; this fails on `hasReport`.
    function test_report_deep_in_the_closing_challenge_period_writes_no_local_record() public {
        _off(119 hours);
        _report(A, 0);
        LocalInfo memory L = o.localView(MID);
        assertFalse(L.hasReport, "a bond posted in the Closing Challenge Period cannot trigger settlement");
    }

    /// Same instant, same no-report state: a `closingChallenge` at hour 119 is refused, and refused because nobody
    /// submitted a result before hour 108 (the whitepaper does not state this precondition; see docs/known-issues.md).
    /// The error must be NoReportBeforeClosingChallenge, not the window or another gate; otherwise the previous test
    /// might only show that the whole contract is closed at hour 119.
    function test_closing_challenge_is_refused_at_the_same_instant_when_nobody_reported() public {
        _off(119 hours);
        (bool ok, uint256 sel) = _closingChallenge(A, 0);
        assertTrue(
            !ok && sel == _want("NoReportBeforeClosingChallenge()"),
            "no closing challenges in a market where nobody submitted a result before hour 108"
        );
        assertEq(markets.bondShares(MID, 0), 0, "a refused closing challenge writes no bond pool shares");
    }

    /// Positive control at the same instant: with a report at 107:59:59 (verification window ends at 119:59:59), a
    /// closing challenge on a different option at hour 119 must go through
    /// (WP Ch.4, "Closing Challenge Period (108 – 120 hours)").
    function test_closing_challenge_is_open_at_the_same_instant_after_a_report_before_108() public {
        _off(WP_H108 - 1);
        vm.prank(A);
        o.report(MID, 0, PayIn.STABLE);
        _off(119 hours);
        (bool ok,) = _closingChallenge(B, 1);
        assertTrue(ok, "with a published result, a closing challenge with a 100 bond is still accepted");
        assertEq(markets.bondShares(MID, 1), 1, "the closing challenge gets one bond pool share");
    }

    /// Boundary pair (1): a report at 107:59:59 is accepted and a closing challenge at exactly hour 108 succeeds; the
    /// switch from reporting to closing challenges is exactly at hour 108 (WP Ch.4, "Rules for Triggering Settlement").
    function test_report_at_107_59_59_then_closing_challenge_at_exactly_108() public {
        _off(WP_H108 - 1);
        (bool okR,) = _report(A, 0);
        assertTrue(okR, "a report before the deadline is accepted");
        _off(WP_H108);
        (bool ok,) = _closingChallenge(B, 1);
        assertTrue(ok, "at exactly hour 108 with a published result, the closing challenge succeeds");
    }

    /// Boundary pair (2): a report at exactly hour 108 is refused (as in
    /// `test_report_at_exactly_108_is_rejected_with_ReportWindowClosed` and
    /// `test_report_at_exactly_108_writes_no_local_record`), and a closing challenge in the same second reverts with
    /// NoReportBeforeClosingChallenge: in a market without a report, both reporting and closing challenges are closed
    /// from hour 108 (WP Ch.4, "Rules for Triggering Settlement").
    function test_report_at_exactly_108_refused_then_closing_challenge_refused_in_the_same_second() public {
        _off(WP_H108);
        (bool okR, uint256 selR) = _report(A, 0);
        assertTrue(!okR && selR == _want("ReportWindowClosed()"), "no reports are accepted from hour 108 on");
        (bool ok, uint256 sel) = _closingChallenge(B, 1);
        assertTrue(
            !ok && sel == _want("NoReportBeforeClosingChallenge()"),
            "the closing challenge in the same second is refused too: nobody submitted a result before hour 108"
        );
    }

    /// Challenge window upper bound, X−1 positive control: a valid challenge at 107:59:59 must reset the 12-hour
    /// verification window (WP Ch.4, "Rules for Triggering Settlement"). The first report must still be inside its
    /// window, otherwise the market is already locally final (WP Ch.4, "3. Parallel Tracks and Mutual Exclusion").
    function test_challenge_one_second_before_108_resets_the_window() public {
        _off(107 hours); // first report stays inside its window; otherwise the market is locally final by 107:59:59
        vm.prank(A);
        o.report(MID, 0, PayIn.STABLE);
        _off(WP_H108 - 1);
        (bool ok,) = _challenge(B, 1);
        assertTrue(ok, "a valid challenge before the deadline must be accepted");
        LocalInfo memory L = o.localView(MID);
        assertEq(
            uint256(L.deadlineAt),
            uint256(END) + WP_H108 - 1 + WP_H12,
            "the challenge resets the verification window to + 12 hours"
        );
    }

    /// Mirror of `test_challenge_one_second_before_108_resets_the_window`: a closing challenge does not reset the
    /// verification window (WP Ch.4, "Closing Challenge Period (108 – 120 hours)").
    ///
    /// That test pins "a challenge resets the window"; this one pins "a closing challenge does not". The two must
    /// exist as a pair: with only one, an implementation that mixes up the two behaviors would still pass. The
    /// comment at the end of `Outcome.closingChallenge` (reporter, option and deadlineAt are not changed) states this
    /// invariant.
    ///
    /// Take an implementation that adds `if (L.hasReport) L.deadlineAt += H12;` to `closingChallenge`. A test that
    /// calls `closingChallenge` with `hasReport == false` never reaches that line, so it would pass either way.
    /// (A market without a report reverts with NoReportBeforeClosingChallenge, so a successful closing challenge
    /// always has a report; this test still pins that deadlineAt does not move.) The test exists, but its state cannot
    /// reach the changed line. What matters is calling `closingChallenge` while a local report is published; the first
    /// assertion below pins that precondition.
    /// The timing follows the challenge test: closing challenges are only open in the Closing Challenge Period
    /// (`closingChallenge` requires `108h ≤ off < 120h`), so the first report comes at hour 107 and its window ends at
    /// `END + 119h`. A closing challenge at hour 110 is then both inside the period and before the window expires,
    /// so the line is reachable.
    function test_closing_challenge_does_not_reset_the_verification_window() public {
        _off(107 hours); // same start as the challenge test: first report inside its window, else final by hour 108
        vm.prank(A);
        o.report(MID, 0, PayIn.STABLE);
        uint40 dl0 = o.localView(MID).deadlineAt; // = END + 107h + 12h = END + 119h
        assertTrue(
            o.localView(MID).hasReport,
            "precondition: a local report is published; otherwise this test cannot reach that line"
        );
        assertEq(
            uint256(dl0), uint256(END) + 107 hours + WP_H12, "precondition: verification window = report time + 12h"
        );

        _off(110 hours); // inside the Closing Challenge Period (108 ≤ 110 < 120) and before the window expires at 119h
        (bool ok,) = _closingChallenge(B, 1); // not the published option 0 (that reverts SameOptionAsCurrent)
        assertTrue(ok, "precondition: the closing challenge itself succeeded; otherwise the next assertion is vacuous");

        assertEq(
            uint256(o.localView(MID).deadlineAt),
            uint256(dl0),
            "a closing challenge only takes a stance and does not reset the verification window: deadlineAt unchanged"
        );
    }

    /// The other side: the closing challenge does take effect (WP Ch.4, "Closing Challenge Period (108 – 120 hours)").
    /// Kept separate from the previous test: asserting only that the window did not move would also pass if the
    /// closing challenge had no effect at all. This test shows it took effect (`contested` set, one bond pool share
    /// issued), so the window stayed put because it should, not because nothing happened.
    function test_closing_challenge_still_takes_effect_without_touching_the_window() public {
        _off(107 hours);
        vm.prank(A);
        o.report(MID, 0, PayIn.STABLE);
        _off(110 hours);
        (bool ok,) = _closingChallenge(B, 1);
        assertTrue(ok, "precondition: the closing challenge succeeded");
        assertTrue(o.localView(MID).contested, "the closing challenge sets the contested flag: it took effect");
        assertEq(markets.bondShares(MID, 1), 1, "the closing challenge gets one bond pool share");
    }

    /// Challenge window upper bound, X: a challenge at exactly hour 108 must be rejected with `ChallengeWindowClosed`,
    /// and the published option must not change at all (a challenge past the deadline cannot reset the timer;
    /// WP Ch.4, "Rules for Triggering Settlement").
    function test_challenge_at_exactly_108_does_not_move_the_posted_option() public {
        _off(107 hours); // as above: window = END + 119h, so the market is still resolving at exactly hour 108
        vm.prank(A);
        o.report(MID, 0, PayIn.STABLE);
        uint40 dl0 = o.localView(MID).deadlineAt;
        _off(WP_H108);
        (, uint256 sel) = _challenge(B, 1);
        assertEq(sel, _want("ChallengeWindowClosed()"), "a challenge from hour 108 on has no effect");
        LocalInfo memory L = o.localView(MID);
        assertEq(uint256(L.option), 0, "a late challenge must not change the published option");
        assertEq(uint256(L.deadlineAt), uint256(dl0), "a late challenge must not reset the verification window");
    }

    // ═════════════════════════════════════════════════════════════════
    // B. UMA initiation window [48h, 120h) (WP Ch.4, "2. UMA External Arbitration (48 – 120 hours)";
    //    WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)"; WP Ch.4, "Timeline Overview")
    // ═════════════════════════════════════════════════════════════════

    /// Lower bound X−1: no initiation at 47:59:59; anyone may request UMA arbitration only from 48 hours after expiry
    /// (WP Ch.4, "2. UMA External Arbitration (48 – 120 hours)").
    function test_uma_one_second_before_48_is_rejected() public {
        _off(WP_H48 - 1);
        (, uint256 sel) = _initUma(A, 0);
        assertEq(sel, _want("NotInUmaWindow()"), "no UMA request before hour 48");
    }

    /// Lower bound X: allowed at exactly hour 48 (closed on the left).
    function test_uma_at_exactly_48_is_accepted() public {
        _off(WP_H48);
        (bool ok,) = _initUma(A, 0);
        assertTrue(ok, "anyone can initiate from hour 48");
        (uint8 st,) = _umaState(0);
        assertEq(uint256(st), uint256(UMA_PENDING), "request is PENDING");
    }

    /// Lower bound X+1: allowed at 48:00:01.
    function test_uma_one_second_after_48_is_accepted() public {
        _off(WP_H48 + 1);
        (bool ok,) = _initUma(A, 0);
        assertTrue(ok, "allowed inside the window");
        (uint8 st,) = _umaState(0);
        assertEq(uint256(st), uint256(UMA_PENDING), "PENDING");
    }

    /// Upper bound X−1, positive control: 119:59:59 is still inside the window (open on the right).
    /// Without it, the three tests below might only show that UMA initiation was closed all along.
    function test_uma_one_second_before_120_is_still_accepted() public {
        _off(WP_H120 - 1);
        (bool ok,) = _initUma(A, 0);
        assertTrue(ok, "hours 48 to 120, open on the right");
        (uint8 st,) = _umaState(0);
        assertEq(uint256(st), uint256(UMA_PENDING), "PENDING");
    }

    /// Upper bound X: must be rejected at exactly hour 120
    /// (WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)").
    /// With the upper bound changed to `< H168` or `< H144`, this fails as `0x00000000 != NotInUmaWindow()`.
    function test_uma_at_exactly_120_is_rejected() public {
        _off(WP_H120);
        (, uint256 sel) = _initUma(A, 0);
        assertEq(sel, _want("NotInUmaWindow()"), "after hour 120, UMA can no longer start a new request");
    }

    /// State side of upper bound X: the rejected call must leave no trace in `umaReq`. A leftover entry would
    /// permanently take that option's dedup slot, turning the rule against repeat requests for the same option
    /// (WP Ch.4, "2. UMA External Arbitration (48 – 120 hours)") into an attack.
    /// With the upper bound changed to `< H168` or `< H144`, this fails as `adapter != 0` / `state == PENDING`.
    function test_uma_at_exactly_120_writes_no_request() public {
        _off(WP_H120);
        _initUma(A, 0);
        (uint8 st, address ad) = _umaState(0);
        assertEq(uint256(st), uint256(UMA_NONE), "a late request must not be stored");
        assertEq(ad, address(0), "a late request must not take the dedup slot");
    }

    /// X+1: must be rejected at 120:00:01 (WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)").
    function test_uma_one_second_after_120_is_rejected() public {
        _off(WP_H120 + 1);
        (, uint256 sel) = _initUma(A, 0);
        assertEq(sel, _want("NotInUmaWindow()"), "rejected once past hour 120");
    }

    /// No initiation anywhere in the commit phase (hours 120 to 144, WP Ch.4, "Timeline Overview"); Community
    /// Sovereign Voting is already running (WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)").
    /// With the upper bound changed to 144 this fails: that pulls the whole commit phase into the initiation window.
    function test_uma_inside_the_commit_phase_is_rejected() public {
        _off(WP_H144 - 1); // 143:59:59, the last second of the commit phase
        (, uint256 sel) = _initUma(A, 0);
        assertEq(sel, _want("NotInUmaWindow()"), "no UMA request in the commit phase");
    }

    /// No initiation at the start of the reveal phase either (hours 144 to 168, WP Ch.4, "Timeline Overview").
    /// With the upper bound changed to 168 this fails; a bound of 144 never gets here, so this test pins the former.
    function test_uma_at_the_start_of_the_reveal_phase_is_rejected() public {
        _off(WP_H144);
        (, uint256 sel) = _initUma(A, 0);
        assertEq(sel, _want("NotInUmaWindow()"), "no UMA request in the reveal phase");
    }

    /// Last second before R: at 167:59:59 initiation is still refused and nothing is stored
    /// (WP Ch.4, "Timeline Overview"). Pins an upper bound changed to 168.
    function test_uma_one_second_before_168_writes_no_request() public {
        _off(WP_H168 - 1);
        _initUma(A, 0);
        (uint8 st, address ad) = _umaState(0);
        assertEq(uint256(st), uint256(UMA_NONE), "no UMA request even in the last second before R");
        assertEq(ad, address(0), "dedup slot is still empty");
    }

    // ═════════════════════════════════════════════════════════════════
    // C. UMA delivery cutoff at 120h, three points: a callback after hour 120 is rejected
    //    (WP Ch.4, "2. UMA External Arbitration (48 – 120 hours)")
    // ═════════════════════════════════════════════════════════════════

    function _initThenDeliverAt(uint256 arriveOff) internal {
        _off(50 hours);
        vm.prank(A);
        o.initiateUma(MID, 1);
        vm.warp(uint256(END) + arriveOff);
        vm.prank(address(adp));
        o.deliverUma(MID, 1, true);
    }

    /// X−1: delivered at 119:59:59 → the lock is written and the market is final; the confirmation arrives before
    /// hour 120 (WP Ch.4, "2. UMA External Arbitration (48 – 120 hours)").
    function test_callback_one_second_before_120_locks_the_market() public {
        _initThenDeliverAt(WP_H120 - 1);
        (uint8 st,, uint8 src, uint40 lockAt) = o.resolution(MID);
        assertEq(uint256(st), uint256(ST_LOCKED), "a confirmation before hour 120 becomes the final result");
        assertEq(uint256(src), uint256(SRC_UMA), "UMA");
        assertEq(uint256(lockAt), uint256(END) + WP_H120 - 1, "locked at delivery time");
    }

    /// X: delivered at exactly hour 120 → only recorded as late, no lock (the check is `≥`, not `>`;
    /// WP Ch.4, "2. UMA External Arbitration (48 – 120 hours)").
    function test_callback_at_exactly_120_is_late_and_does_not_lock() public {
        _initThenDeliverAt(WP_H120);
        (uint8 st,,,) = o.resolution(MID);
        assertEq(uint256(st), uint256(ST_RESOLVING), "a callback at hour 120 no longer writes a result");
    }

    /// Request state at X: the delivery at exactly hour 120 must end as LATE (4), not LOCKED (2).
    function test_callback_at_exactly_120_is_recorded_as_LATE() public {
        _initThenDeliverAt(WP_H120);
        (uint8 s,) = _umaState(1);
        assertEq(uint256(s), uint256(UMA_LATE), "a late callback is only recorded");
    }

    /// X+1: 120:00:01 is late too (WP Ch.4, "2. UMA External Arbitration (48 – 120 hours)").
    function test_callback_one_second_after_120_is_late() public {
        _initThenDeliverAt(WP_H120 + 1);
        (uint8 s,) = _umaState(1);
        assertEq(uint256(s), uint256(UMA_LATE), "a callback after hour 120 is rejected");
    }

    // ═════════════════════════════════════════════════════════════════
    // D. Natural state at R = E + 168h (WP Ch.4, "Timeline Overview")
    // ═════════════════════════════════════════════════════════════════

    /// Moves the market to R = E + 168h (WP Ch.4, "Timeline Overview") with nobody voting → governance failure
    /// (WP Ch.5, "Final Determination": topVotes == 0).
    function _atGovFailure() internal returns (uint40 R) {
        R = uint40(uint256(END) + WP_H168);
        vm.warp(uint256(R));
        // VotingStub's default tally is all zero → govFailed(0, false) == true
    }

    /// Precondition: from R on, the market is in governance failure by itself (WP Ch.4, "Timeline Overview").
    function test_premise_natural_state_at_R_is_gov_failed() public {
        _atGovFailure();
        (uint8 st,, uint8 src,) = o.resolution(MID);
        assertEq(uint256(st), uint256(ST_GOV_FAILED), "precondition: no path reached a result -> governance failure");
        assertEq(uint256(src), uint256(SRC_GOV), "precondition: source = Community Sovereign Voting");
    }
}

// ═════════════════════════════════════════════════════════════════════════
// Part 2: a market already locked by local reporting or UMA never starts Community Sovereign Voting
//
// WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)": if local reporting or UMA has locked a final result
// before the Community Sovereign Voting stage, Community Sovereign Voting does not start.
// Implementation: `Outcome.commitGate` returns code 4 (LOCKED) with the source when `_lockOf` finds a lock;
// `SovereignVoting._openCase` reverts `MarketLocked(src)` on code 4.
// `test/unit/VotingGates.t.sol` covers codes 1 / 2 / 3 / 0; code 4 is covered here.
// ═════════════════════════════════════════════════════════════════════════
contract VotingLockGateTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    AdapterStub adp;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address constant V = address(0x901E);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;
    uint256 constant MID = 1;
    uint40 END;

    uint256 constant WP_H120 = 120 hours; // start of the commit phase (WP Ch.4, "Timeline Overview")
    uint8 constant SRC_LOCAL = 1; // UnrigTypes.Source
    uint8 constant SRC_UMA = 2;
    uint8 constant CODE_LOCKED = 4; // UnrigTypes.CommitGateCode

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        markets = new MarketsStub();
        adp = new AdapterStub();
        admin.setAdapter(address(adp));
        unrig = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0 = new ERC20Mock("DAI", "DAI", 18);
        a1 = new ERC20Mock("WETH", "WETH", 18);

        address predicted = _addrOf(address(this), vm.getNonce(address(this)) + 2);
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
        assertEq(address(voting), predicted, "predicted voting");

        END = uint40(T0 + 1 days);
        markets.setBrief(MID, CREATOR, END, 3, uint40(T0));

        unrig.transfer(V, 1_000_000e18);
        vm.prank(V);
        unrig.approve(address(stk), type(uint256).max);
        vm.prank(V);
        stk.stake(500_000e18, 0);
    }

    function _addrOf(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    /// Extract the selector (uint32) and the first argument separately, so failures print numbers
    function _sel(bytes memory r) internal pure returns (uint256) {
        if (r.length < 4) return 0;
        bytes4 x = bytes4(r[0]) | (bytes4(r[1]) >> 8) | (bytes4(r[2]) >> 16) | (bytes4(r[3]) >> 24);
        return uint256(uint32(x));
    }

    function _arg(bytes memory r) internal pure returns (uint256 v) {
        if (r.length < 36) return type(uint256).max; // no argument: an impossible value, not a silent 0
        assembly ("memory-safe") {
            v := mload(add(r, 36))
        }
    }

    function _want(string memory sig) internal pure returns (uint256) {
        return uint256(uint32(bytes4(keccak256(bytes(sig)))));
    }

    function _commit() internal returns (bool ok, bytes memory ret) {
        vm.prank(V);
        (ok, ret) = address(voting)
            .call(
                abi.encodeWithSignature(
                    "commit(uint256,bytes32,uint96,uint32)", MID, bytes32(uint256(1)), uint96(1e18), uint32(0)
                )
            );
    }

    /// The creator reports in the exclusive period and the 12-hour verification window runs out → local finality
    /// (WP Ch.4, "Creator Exclusive Reporting Period (0 – 12 hours)";
    /// WP Ch.4, "3. Parallel Tracks and Mutual Exclusion")
    function _lockLocally() internal {
        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        o.report(MID, 1, PayIn.STABLE);
    }

    /// Initiated and confirmed inside the window → UMA finality
    /// (WP Ch.4, "2. UMA External Arbitration (48 – 120 hours)")
    function _lockByUma() internal {
        vm.warp(uint256(END) + 50 hours);
        vm.prank(V);
        o.initiateUma(MID, 2);
        vm.prank(address(adp));
        o.deliverUma(MID, 2, true);
    }

    // ───────────────────────────────────────────────────────────────

    /// Precondition / positive control: an unlocked market must open a case in the first second of the commit phase
    /// (WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)").
    /// Without it, the tests below might only show that the commit phase cannot be entered at all.
    function test_premise_unlocked_market_opens_a_case_at_120h() public {
        vm.warp(uint256(END) + WP_H120);
        (bool ok,) = _commit();
        assertTrue(ok, "an unlocked market opens a case normally in the commit phase");
        (,,, bool opened,) = voting.caseOf(MID);
        assertTrue(opened, "precondition: the case really opened");
    }

    /// Locked locally → `commitGate` must return code 4 with source LOCAL
    /// (WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)").
    function test_locally_locked_market_reports_code4_to_sovereign_voting() public {
        _lockLocally();
        vm.warp(uint256(END) + WP_H120);
        (uint8 code, uint8 src,,,) = o.commitGate(MID);
        assertEq(uint256(code), uint256(CODE_LOCKED), "locked -> code 4");
        assertEq(uint256(src), uint256(SRC_LOCAL), "source = local reporting");
    }

    /// Local branch: code 4 must become the revert `MarketLocked(1)`, with its argument
    /// (WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)").
    /// Without the `code == 4` check in `SovereignVoting._openCase`, this fails with revert data that is not
    /// `MarketLocked(1)`.
    function test_voting_rejects_a_locally_locked_market_with_MarketLocked_1() public {
        _lockLocally();
        vm.warp(uint256(END) + WP_H120);
        (bool ok, bytes memory ret) = _commit();
        assertFalse(ok, "a locked market does not start Community Sovereign Voting");
        assertEq(_sel(ret), _want("MarketLocked(uint8)"), "code 4 -> MarketLocked");
        assertEq(_arg(ret), uint256(SRC_LOCAL), "MarketLocked argument = source 1 (local reporting)");
    }

    /// State side: after the rejection the case must still be unopened.
    /// Without that check the case would open with `E = 0` (`commitGate` does not compute E for code 4), locking
    /// these stakes into a period that never settles, which is exactly what
    /// WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)" rules out.
    function test_no_case_is_opened_for_a_locally_locked_market() public {
        _lockLocally();
        vm.warp(uint256(END) + WP_H120);
        _commit();
        (,,, bool opened,) = voting.caseOf(MID);
        assertFalse(opened, "Community Sovereign Voting does not start -> no case may open");
    }

    /// State side (2): after the rejection the voter must have no ballot
    /// (WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)").
    function test_no_ballot_survives_the_locked_market_commit() public {
        _lockLocally();
        vm.warp(uint256(END) + WP_H120);
        _commit();
        (uint96 amt,,) = voting.ballotOf(MID, V);
        assertEq(uint256(amt), 0, "a blocked commit must leave no ballot");
    }

    /// Locked by UMA → code 4 with source UMA: the other path in
    /// WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)"; also pins that the source is right.
    function test_uma_locked_market_reports_code4_with_source_uma() public {
        _lockByUma();
        vm.warp(uint256(END) + WP_H120);
        (uint8 code, uint8 src,,,) = o.commitGate(MID);
        assertEq(uint256(code), uint256(CODE_LOCKED), "locked by UMA -> code 4");
        assertEq(uint256(src), uint256(SRC_UMA), "source = UMA");
    }

    /// UMA branch: `MarketLocked(2)`; the argument must be UMA
    /// (WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)").
    function test_voting_rejects_a_uma_locked_market_with_MarketLocked_2() public {
        _lockByUma();
        vm.warp(uint256(END) + WP_H120);
        (bool ok, bytes memory ret) = _commit();
        assertFalse(ok, "a market locked by UMA does not start Community Sovereign Voting");
        assertEq(_sel(ret), _want("MarketLocked(uint8)"), "code 4 -> MarketLocked");
        assertEq(_arg(ret), uint256(SRC_UMA), "MarketLocked argument = source 2 (UMA)");
    }

    /// State side (3), UMA branch: the case is still unopened
    /// (WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)").
    function test_no_case_is_opened_for_a_uma_locked_market() public {
        _lockByUma();
        vm.warp(uint256(END) + WP_H120);
        _commit();
        (,,, bool opened,) = voting.caseOf(MID);
        assertFalse(opened, "locked by UMA -> no case may open");
    }
}
