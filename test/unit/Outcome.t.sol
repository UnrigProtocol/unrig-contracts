// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, VotingStub, MarketsStub, OutcomeHarness} from "../mocks/SettlementStubs.sol";
import {UmaAdapter} from "../../src/UmaAdapter.sol";
import {WETH9Mock} from "../mocks/WETH9Mock.sol";
import {UmaOOv3Mock} from "../mocks/UmaOOv3Mock.sol";
import {PayIn} from "../../src/interfaces/UnrigTypes.sol";
import {LocalInfo} from "../../src/interfaces/LensTypes.sol";
import {Windows} from "../../src/lib/Windows.sol";
import {
    CreatorExclusivePeriod,
    CreatorCannotReportVoid,
    AlreadyReported,
    CreatorCannotBackupReport,
    SameOptionAsCurrent,
    CreatorDidNotReport,
    NotInClosingChallengePeriod,
    NoReportBeforeClosingChallenge,
    MarketLocked,
    NotInUmaWindow,
    DuplicateUmaRequest,
    UnauthorizedAdapter,
    OnlyOracle,
    InvalidOption,
    MarketNotFound
} from "../../src/interfaces/UnrigErrors.sol";

/// Behavior tests for Outcome and UmaAdapter.
/// Callees: Admin / SovereignVoting / Markets stubs + WETH9Mock + UmaOOv3Mock (minimum bond 0.1 WETH, the same as the
/// Fixture default).
contract OutcomeTest is TestBase {
    AdminStub admin;
    VotingStub voting;
    MarketsStub markets;
    OutcomeHarness o;
    WETH9Mock weth;
    UmaOOv3Mock oo;
    UmaAdapter adapter;

    address constant CREATOR = address(0xC0);
    address constant A = address(0xA1);
    address constant B = address(0xB2);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant MID = 1;
    uint40 END;

    function setUp() public {
        vm.warp(T0);
        admin = new AdminStub();
        voting = new VotingStub();
        markets = new MarketsStub();
        o = new OutcomeHarness(address(markets), address(admin), address(voting));
        weth = new WETH9Mock();
        oo = new UmaOOv3Mock();
        oo.setMinimumBond(address(weth), 0.1 ether);
        adapter = new UmaAdapter(address(oo), address(weth), address(o), address(markets), "ASSERT_TRUTH", 7200);
        admin.setAdapter(address(adapter));
        END = uint40(T0 + 1 days);
        markets.setBrief(MID, CREATOR, END, 2, uint40(T0));
        string[] memory labels = new string[](2);
        labels[0] = "Yes";
        labels[1] = "No";
        markets.setText(MID, "Will X happen?", "Resolves YES if X happens before the deadline.", labels);
        vm.deal(address(this), 10 ether);
    }

    function _at(uint256 hoursBase) internal {
        vm.warp(END + hoursBase);
    }

    // ===== Void clause =====

    function test_protocol_clause_bytes() public view {
        bytes memory c = o.PROTOCOL_CLAUSE();
        assertEq(c.length, 1021, "length");
        assertEq(keccak256(c), 0x79639784436e005ed67777e3f23b42907012d75608dfae95b836707b1f2f697c, "keccak");
    }

    // ===== report =====

    function test_report_creator_exclusive_period() public {
        vm.warp(END + 1 hours);
        vm.prank(A);
        vm.expectRevert(CreatorExclusivePeriod.selector);
        o.report(MID, 0, PayIn.STABLE);
        vm.prank(CREATOR);
        vm.expectRevert(CreatorCannotReportVoid.selector);
        o.report(MID, 2, PayIn.STABLE);
        vm.prank(CREATOR);
        o.report(MID, 1, PayIn.STABLE);
        LocalInfo memory L = o.localView(MID);
        assertTrue(L.hasReport && L.creatorReported && !L.contested, "local");
        assertEq(uint256(L.option), 1, "option");
        assertEq(uint256(L.deadlineAt), END + 13 hours, "deadline = now + 12h");
        assertTrue(markets.creatorBondBound(MID), "bindCreatorBond called");
        vm.prank(CREATOR);
        vm.expectRevert(AlreadyReported.selector);
        o.report(MID, 0, PayIn.STABLE);
        (uint8 ph,,, uint8 opt,,,, uint40 dl) = o.phase(MID);
        assertEq(uint256(ph), 3, "phase creator exclusive");
        assertEq(uint256(opt), 1, "phase option");
        assertEq(uint256(dl), END + 13 hours, "phase deadline");
        // Time-based lock: still resolving at deadline − 1, locked locally from deadline on
        vm.warp(END + 13 hours - 1);
        (uint8 st,,,) = o.resolution(MID);
        assertEq(uint256(st), 2, "RESOLVING");
        vm.warp(END + 13 hours);
        uint8 src;
        uint40 lockAt;
        (st,, src, lockAt) = o.resolution(MID);
        (, uint8 result,,) = o.resolution(MID);
        assertEq(uint256(st), 3, "LOCKED");
        assertEq(uint256(result), 1, "result");
        assertEq(uint256(src), 1, "LOCAL");
        assertEq(uint256(lockAt), END + 13 hours, "lockAt = deadline");
    }

    function test_backup_report_and_challenge() public {
        _at(Windows.B12);
        vm.prank(CREATOR);
        vm.expectRevert(CreatorCannotBackupReport.selector);
        o.report(MID, 0, PayIn.STABLE);
        vm.prank(A);
        o.report(MID, 0, PayIn.STABLE);
        assertEq(markets.bondEntries(MID), 1, "500 pulled via depositBond");
        vm.prank(B);
        vm.expectRevert(SameOptionAsCurrent.selector);
        o.challenge(MID, 0, PayIn.STABLE);
        vm.prank(CREATOR);
        vm.expectRevert(CreatorDidNotReport.selector);
        o.challenge(MID, 1, PayIn.STABLE);
        vm.warp(END + 20 hours);
        vm.prank(B);
        o.challenge(MID, 1, PayIn.STABLE);
        LocalInfo memory L = o.localView(MID);
        assertEq(L.reporter, B, "reporter");
        assertEq(uint256(L.deadlineAt), END + 32 hours, "window reset");
        assertEq(markets.bondShares(MID, 1), 1, "share on 1");
    }

    // ===== closingChallenge: five endpoints =====

    /// The five endpoints are tested on a market that has a report from before hour 108: a market with no report takes
    /// no closing challenges in the Closing Challenge Period (see the next test).
    /// The report is made at 100h (deadline 112h, later than 108h, so the market is not yet locally locked at 108h).
    /// The first closing challenge at 108h sets contested, so the market does not lock locally at 112h; a closing
    /// challenge still goes through at 120h − 1, and 120h gets NotInClosingChallengePeriod rather than MarketLocked.
    function test_closingChallenge_endpoints() public {
        vm.warp(END + 100 hours);
        vm.prank(A);
        o.report(MID, 0, PayIn.STABLE); // deadline = 112h
        vm.warp(END + Windows.B108 - 1);
        vm.prank(B);
        vm.expectRevert(NotInClosingChallengePeriod.selector);
        o.closingChallenge(MID, 1, PayIn.STABLE);
        vm.warp(END + Windows.B108);
        vm.prank(B);
        o.closingChallenge(MID, 1, PayIn.STABLE);
        assertTrue(o.localView(MID).contested, "first join marks contested");
        vm.warp(END + Windows.B120 - 1);
        vm.prank(B);
        o.closingChallenge(MID, 1, PayIn.STABLE); // same option again (differs from the published result): accepted
        assertEq(markets.bondShares(MID, 1), 2, "two shares");
        vm.warp(END + Windows.B120);
        vm.prank(B);
        vm.expectRevert(NotInClosingChallengePeriod.selector);
        o.closingChallenge(MID, 1, PayIn.STABLE);
        vm.warp(END + Windows.B168);
        vm.prank(B);
        // rejected by the earlier check: governance has decided (zero votes → governance failure)
        vm.expectRevert(abi.encodeWithSelector(MarketLocked.selector, uint8(3)));
        o.closingChallenge(MID, 1, PayIn.STABLE);
    }

    /// In a market where nobody submitted a result before hour 108, every closing challenge in [108h, 120h) reverts
    /// with NoReportBeforeClosingChallenge, for any option (Void included) and any caller (the creator included:
    /// this check runs before the creator checks), and writes no state. Outside the window
    /// NotInClosingChallengePeriod still comes first. The whitepaper does not state this precondition; see
    /// docs/known-issues.md.
    function test_closingChallenge_no_report_refused() public {
        uint256[3] memory at = [uint256(Windows.B108), 110 hours, uint256(Windows.B120) - 1];
        for (uint256 i; i < 3; ++i) {
            vm.warp(END + at[i]);
            vm.prank(A);
            vm.expectRevert(NoReportBeforeClosingChallenge.selector);
            o.closingChallenge(MID, 0, PayIn.STABLE);
            vm.prank(A);
            vm.expectRevert(NoReportBeforeClosingChallenge.selector);
            o.closingChallenge(MID, 2, PayIn.STABLE); // Void
            vm.prank(CREATOR);
            vm.expectRevert(NoReportBeforeClosingChallenge.selector);
            o.closingChallenge(MID, 1, PayIn.STABLE);
        }
        LocalInfo memory L = o.localView(MID);
        assertTrue(!L.hasReport && !L.contested, "no report, not contested");
        assertEq(markets.bondEntries(MID), 0, "no bond entry written");
        assertEq(
            markets.bondShares(MID, 0) + markets.bondShares(MID, 1) + markets.bondShares(MID, 2),
            0,
            "no bond share written"
        );
        vm.warp(END + Windows.B108 - 1);
        vm.prank(A);
        vm.expectRevert(NotInClosingChallengePeriod.selector);
        o.closingChallenge(MID, 0, PayIn.STABLE);
        vm.warp(END + Windows.B120);
        vm.prank(A);
        vm.expectRevert(NotInClosingChallengePeriod.selector);
        o.closingChallenge(MID, 0, PayIn.STABLE);
    }

    /// A report exists but the creator never reported: a closing challenge by the creator still reverts with
    /// CreatorDidNotReport (NoReportBeforeClosingChallenge is only for a market with no report).
    function test_closingChallenge_creator_who_did_not_report_with_a_report_present() public {
        vm.warp(END + 100 hours);
        vm.prank(A);
        o.report(MID, 0, PayIn.STABLE);
        vm.warp(END + 110 hours);
        vm.prank(CREATOR);
        vm.expectRevert(CreatorDidNotReport.selector);
        o.closingChallenge(MID, 1, PayIn.STABLE);
    }

    function test_closingChallenge_contested_blocks_local_win() public {
        vm.warp(END + 100 hours);
        vm.prank(A);
        o.report(MID, 0, PayIn.STABLE); // deadline = 112h
        vm.warp(END + 110 hours);
        vm.prank(B);
        vm.expectRevert(SameOptionAsCurrent.selector);
        o.closingChallenge(MID, 0, PayIn.STABLE);
        vm.prank(B);
        o.closingChallenge(MID, 1, PayIn.STABLE);
        assertTrue(o.localView(MID).contested, "contested");
        vm.warp(END + 113 hours);
        (uint8 st,,,) = o.resolution(MID);
        assertEq(uint256(st), 2, "still RESOLVING after deadline");
        (uint8 code,,,,) = o.commitGate(MID);
        assertEq(uint256(code), 3, "not yet commit phase");
        vm.warp(END + Windows.B120);
        uint40 E;
        uint8 n;
        uint40 startTime;
        (code,, E, n, startTime) = o.commitGate(MID);
        assertEq(uint256(code), 0, "commit open");
        assertEq(uint256(E), END, "E");
        assertEq(uint256(n), 2, "n");
        assertEq(uint256(startTime), T0, "startTime");
    }

    // ===== Outcome: small tests =====

    /// `option > n` on each of the four entry points.
    /// `option > n` → revert `InvalidOption()`; report, challenge, closingChallenge and initiateUma all go through this
    /// common check. The test tries them in turn.
    ///
    /// The out-of-range value is exactly n + 1, not 255: otherwise an off-by-one mutation such as `option > n + 1`
    /// would slip through.
    function test_invalid_option_on_four_entries() public {
        (,, uint8 n,) = markets.brief(MID);
        assertEq(uint256(n), 2, "precondition: this market has n = 2, valid options 0/1/2");
        uint8 bad = n + 1;
        assertEq(uint256(bad), 3, "precondition: the out-of-range value is exactly n + 1");

        // (1) report
        vm.warp(END + 20 hours);
        vm.prank(A);
        vm.expectRevert(InvalidOption.selector);
        o.report(MID, bad, PayIn.STABLE);
        // positive control: option == n is valid and the report goes through
        vm.prank(A);
        o.report(MID, n, PayIn.STABLE);
        assertEq(uint256(o.localView(MID).option), uint256(n), "positive: option == n is valid");

        // (2) challenge
        vm.warp(END + 24 hours);
        vm.prank(B);
        vm.expectRevert(InvalidOption.selector);
        o.challenge(MID, bad, PayIn.STABLE);

        // (3) closingChallenge (Closing Challenge Period)
        vm.warp(END + Windows.B108);
        vm.prank(A);
        vm.expectRevert(InvalidOption.selector);
        o.closingChallenge(MID, bad, PayIn.STABLE);

        // (4) initiateUma
        uint256 bond = adapter.requiredBond();
        vm.warp(END + 50 hours);
        vm.expectRevert(InvalidOption.selector);
        o.initiateUma{value: bond}(MID, bad);

        // a market that does not exist hits MarketNotFound first, not InvalidOption (the checks run in a fixed order)
        vm.expectRevert(abi.encodeWithSelector(MarketNotFound.selector, uint256(999)));
        o.initiateUma{value: bond}(999, bad);
    }

    /// The `tie` bit counts on the Outcome side too.
    /// `govFailed(top, tie) = (top == 0) ‖ tie`, called as `if Windows.govFailed(top, tie)`.
    ///
    /// This test sets that bit to true in `Outcome._natural`, so a call site rewritten as `govFailed(top, false)` is
    /// caught here (that version still gets the zero-vote half right).
    function test_tie_bit_counts_in_outcome() public {
        vm.warp(END + Windows.B168);
        uint96 topSet = 100;
        assertTrue(topSet > 0, "precondition: nonzero votes, otherwise this tests the zero-vote half");

        // negative: tie → governance failure
        voting.setTally(MID, topSet, true, 1);
        (uint8 st, uint8 result, uint8 src, uint40 lockAt) = o.resolution(MID);
        assertEq(uint256(st), 4, unicode"tie → GOV_FAILED");
        assertEq(uint256(result), 0, "result is 0 on governance failure");
        assertEq(uint256(src), 3, "source Gov");
        assertEq(uint256(lockAt), END + Windows.B168, "lockAt = R");
        (uint8 ph,,,,,,,) = o.phase(MID);
        assertEq(uint256(ph), 10, "phase = GOV_FAILED");

        // positive control: same fixture, only the tie bit flipped
        voting.setTally(MID, topSet, false, 1);
        (st, result, src, lockAt) = o.resolution(MID);
        assertEq(uint256(st), 3, unicode"no tie → LOCKED");
        assertEq(uint256(result), 1, "result = leader");
        assertEq(uint256(src), 3, "source Gov");
        (ph,,,,,,,) = o.phase(MID);
        assertEq(uint256(ph), 9, "phase = LOCKED");
    }

    /// The creator check reads `creatorReported`, not `reporter`.
    /// `if msg.sender == creator: !L.creatorReported → revert CreatorDidNotReport()`; the creator must have made the
    /// first report in the Creator Exclusive Reporting Period. A creator who reported and was then challenged can
    /// counter-challenge as usual.
    ///
    /// In `test_backup_report_and_challenge`, `reporter == A` and `creatorReported == false`, so both checks give the
    /// same answer: with `!L.creatorReported` replaced by `L.reporter != creator`, that test still passes.
    /// This test builds a state where the two differ: the creator made the first report (`creatorReported == true`),
    /// but B's challenge has overwritten `reporter` with B.
    function test_creator_column_reads_creatorReported_not_reporter() public {
        vm.warp(END + 1 hours);
        vm.prank(CREATOR);
        o.report(MID, 1, PayIn.STABLE);
        assertTrue(o.localView(MID).creatorReported, "creator made the first report");
        assertEq(o.localView(MID).reporter, CREATOR, "reporter = CREATOR");

        // creator's first report at END+1h ⇒ deadline END+13h; B must challenge before then, or the market is locked
        vm.warp(END + 10 hours);
        vm.prank(B);
        o.challenge(MID, 0, PayIn.STABLE);
        assertEq(uint256(o.localView(MID).deadlineAt), END + 22 hours, "the challenge moves the window to nowTs + 12h");
        assertEq(o.localView(MID).reporter, B, "precondition: the challenge has overwritten reporter with B");
        assertTrue(o.localView(MID).creatorReported, "precondition: creatorReported is still true");
        assertTrue(o.localView(MID).reporter != CREATOR, "precondition: the two checks now give different answers");

        // the counter-challenge works as usual and must succeed (inside the new window ending at END+22h)
        vm.warp(END + 20 hours);
        vm.prank(CREATOR);
        o.challenge(MID, 1, PayIn.STABLE);
        LocalInfo memory L = o.localView(MID);
        assertEq(L.reporter, CREATOR, "reporter is back to the creator after the counter-challenge");
        assertEq(uint256(L.option), 1, "option");
        assertTrue(L.creatorReported, "creatorReported");
    }

    /// Outcome's ETH balance never moves.
    /// At the end of every transaction: the adapter's WETH balance = 0 and its allowance to OO = 0; Outcome's ETH
    /// balance is unchanged; `report / challenge / closingChallenge / deliverUma` take no ETH (not payable); Outcome
    /// has no `receive()`.
    ///
    /// The balance is seeded to nonzero first; otherwise "unchanged" is just 0 == 0.
    function test_outcome_eth_balance_never_moves() public {
        vm.deal(address(o), 3 ether);
        uint256 bal0 = address(o).balance;
        assertTrue(bal0 > 0, "precondition: Outcome's balance is nonzero, otherwise 'unchanged' is 0 == 0");

        // (1) plain transfer: there is no receive(), so it is rejected
        (bool ok,) = address(o).call{value: 1 wei}("");
        assertFalse(ok, "no receive(), a plain transfer is rejected");
        assertEq(address(o).balance, bal0, "balance unchanged");

        // (2) call each of the four non-payable entry points with a value
        vm.warp(END + 20 hours);
        (ok,) = address(o).call{value: 1 wei}(
            abi.encodeWithSignature("report(uint256,uint8,uint8)", MID, uint8(1), uint8(0))
        );
        assertFalse(ok, "report is not payable");
        (ok,) = address(o).call{value: 1 wei}(
            abi.encodeWithSignature("challenge(uint256,uint8,uint8)", MID, uint8(1), uint8(0))
        );
        assertFalse(ok, "challenge is not payable");
        (ok,) = address(o).call{value: 1 wei}(
            abi.encodeWithSignature("closingChallenge(uint256,uint8,uint8)", MID, uint8(1), uint8(0))
        );
        assertFalse(ok, "closingChallenge is not payable");
        (ok,) = address(o).call{value: 1 wei}(
            abi.encodeWithSignature("deliverUma(uint256,uint8,bool)", MID, uint8(1), true)
        );
        assertFalse(ok, "deliverUma is not payable");
        assertEq(address(o).balance, bal0, "balance still unchanged after the four entry points");

        // (3) initiateUma success path: the ETH goes on to the adapter as is, Outcome keeps not a single wei
        uint256 bond = adapter.requiredBond();
        vm.warp(END + 50 hours);
        vm.deal(A, 1 ether);
        vm.prank(A);
        o.initiateUma{value: bond}(MID, 1);
        assertEq(address(o).balance, bal0, "balance is still bal0 after a successful initiation");
    }

    /// The requester is passed from Outcome all the way to the OOv3 `asserter`.
    /// `submit{value: msg.value}(mid, option, n, msg.sender)`: the fourth argument is whoever called `initiateUma`;
    /// the asserter is the requester (who gets the bond back on a win).
    ///
    /// This test pins the Outcome → adapter leg: a version that passes `address(this)` as the fourth argument must
    /// fail here. The test contract initiating by itself is exactly the degenerate case, so A and B initiate instead.
    function test_requester_flows_through_to_asserter() public {
        assertTrue(
            A != address(this) && A != address(o) && A != address(adapter), "precondition: A differs from all three"
        );
        uint256 bond = adapter.requiredBond();
        vm.warp(END + 50 hours);

        vm.deal(A, 1 ether);
        vm.prank(A);
        o.initiateUma{value: bond}(MID, 1);
        (,,, bytes32 idA) = o.umaRequest(MID, 1);
        assertEq(oo.assertionOf(idA).asserter, A, "the asserter is the requester, not Outcome and not the adapter");

        // positive control: a second requester; the asserter really follows msg.sender and is not a constant
        vm.deal(B, 1 ether);
        vm.prank(B);
        o.initiateUma{value: bond}(MID, 0);
        (,,, bytes32 idB) = o.umaRequest(MID, 0);
        assertEq(oo.assertionOf(idB).asserter, B, "the second assertion's asserter is B");
        assertTrue(idA != idB, "precondition: the two are different assertions");
    }

    // ===== UMA =====

    function test_uma_initiate_and_lock() public {
        vm.warp(END + 47 hours);
        vm.expectRevert(NotInUmaWindow.selector);
        o.initiateUma{value: 0.1 ether}(MID, 0);
        vm.warp(END + 50 hours);
        o.initiateUma{value: 0.1 ether}(MID, 1);
        o.initiateUma{value: 0.1 ether}(MID, 0);
        vm.expectRevert(DuplicateUmaRequest.selector);
        o.initiateUma{value: 0.1 ether}(MID, 1);
        (address ad, uint8 state, uint40 arr, bytes32 id1) = o.umaRequest(MID, 1);
        assertEq(ad, address(adapter), "adapter bound");
        assertEq(uint256(state), 1, "PENDING");
        assertEq(uint256(arr), 0, "no arrival");
        assertTrue(id1 != bytes32(0), "assertion id");
        assertEq(weth.balanceOf(address(adapter)), 0, "adapter holds no WETH");
        assertEq(adapter.requiredBond(), 0.1 ether, "requiredBond");
        (uint256 rm, uint8 ro, bool known) = adapter.recOf(id1);
        assertTrue(known && rm == MID && ro == 1, "recOf");
        vm.expectRevert(UnauthorizedAdapter.selector);
        o.deliverUma(MID, 1, true);
        vm.expectRevert(OnlyOracle.selector);
        adapter.assertionResolvedCallback(id1, true);

        vm.warp(END + 52 hours);
        oo.resolve(id1, true); // OOv3 → adapter → deliverUma: locks
        (uint8 st, uint8 result, uint8 src, uint40 lockAt) = o.resolution(MID);
        assertTrue(st == 3 && result == 1 && src == 2, "LOCKED by UMA");
        assertEq(uint256(lockAt), END + 52 hours, "lockAt = arrival U");
        (, state,,) = o.umaRequest(MID, 1);
        assertEq(uint256(state), 2, "LOCKED");
        (,,, bytes32 id0) = o.umaRequest(MID, 0);
        oo.resolve(id0, true); // already locked by another path: ignored
        (, state,,) = o.umaRequest(MID, 0);
        assertEq(uint256(state), 5, "IGNORED_LOCKED");
        (uint8 code, uint8 csrc,,,) = o.commitGate(MID);
        assertTrue(code == 4 && csrc == 2, "commitGate LOCKED(UMA)");
        (uint8 ph, uint40 E,,,,,,) = o.phase(MID);
        assertTrue(ph == 9 && E == END, "phase LOCKED with E");
    }

    function test_uma_rejected_and_late() public {
        vm.warp(END + 50 hours);
        o.initiateUma{value: 0.1 ether}(MID, 0);
        o.initiateUma{value: 0.1 ether}(MID, 1);
        (,,, bytes32 id0) = o.umaRequest(MID, 0);
        (,,, bytes32 id1) = o.umaRequest(MID, 1);
        oo.resolve(id0, false);
        (, uint8 state,,) = o.umaRequest(MID, 0);
        assertEq(uint256(state), 3, "REJECTED");
        vm.warp(END + Windows.B120);
        oo.resolve(id1, true); // late
        uint40 arr;
        (, state, arr,) = o.umaRequest(MID, 1);
        assertEq(uint256(state), 4, "LATE");
        assertEq(uint256(arr), END + Windows.B120, "arrivalAt");
        (uint8 st,,,) = o.resolution(MID);
        assertEq(uint256(st), 2, "still RESOLVING");
    }

    function test_gov_paths_and_commitGate_codes() public {
        (uint8 code,,,,) = o.commitGate(9);
        assertEq(uint256(code), 1, "NOT_FOUND");
        (code,,,,) = o.commitGate(MID);
        assertEq(uint256(code), 2, "NOT_ENDED");
        vm.warp(END + Windows.B168);
        (uint8 st, uint8 result, uint8 src, uint40 lockAt) = o.resolution(MID);
        assertTrue(st == 4 && result == 0 && src == 3, "GOV_FAILED on zero tally");
        assertEq(uint256(lockAt), END + Windows.B168, "lockAt = R");
        voting.setTally(MID, 5, false, 1);
        (st, result, src,) = o.resolution(MID);
        assertTrue(st == 3 && result == 1 && src == 3, "LOCKED by GOV");
        (code,,,,) = o.commitGate(MID);
        assertEq(uint256(code), 3, "past commit phase");
        vm.prank(A);
        vm.expectRevert(abi.encodeWithSelector(MarketNotFound.selector, uint256(9)));
        o.report(9, 0, PayIn.STABLE);
    }

    function test_phase_codes() public {
        markets.setBrief(3, CREATOR, END, 2, uint40(T0 + 10));
        (uint8 ph, uint40 E,,,,,,) = o.phase(3);
        assertTrue(ph == 1 && E == 0, "NOT_STARTED");
        (ph,,,,,,,) = o.phase(MID);
        assertEq(uint256(ph), 2, "TRADING");
        vm.warp(END + 50 hours);
        uint40 nextAt;
        (ph, E, nextAt,,,,,) = o.phase(MID);
        assertTrue(ph == 5 && E == END && nextAt == END + Windows.B108, "BACKUP_UMA");
        vm.warp(END + 110 hours);
        bool hasReport;
        (ph,, nextAt,, hasReport,,,) = o.phase(MID);
        assertTrue(ph == 6 && nextAt == END + Windows.B120, "CLOSING_CHALLENGE_UMA");
        assertFalse(
            hasReport,
            "code 6 but no report: a closing challenge would be refused now (front end checks ph == 6 and hasReport)"
        );
        vm.warp(END + 130 hours);
        (ph,, nextAt,,,,,) = o.phase(MID);
        assertTrue(ph == 7 && nextAt == END + Windows.B144, "COMMIT");
        vm.warp(END + 150 hours);
        (ph,, nextAt,,,,,) = o.phase(MID);
        assertTrue(ph == 8 && nextAt == END + Windows.B168, "REVEAL");
        vm.warp(END + Windows.B168);
        (ph,, nextAt,,,,,) = o.phase(MID);
        assertTrue(ph == 10 && nextAt == 0, "GOV_FAILED");
        (ph,,,,,,,) = o.phase(9);
        assertEq(uint256(ph), 0, "NONE");
    }

    function test_lock_slot_preimage() public view {
        assertEq(o.lockSlot(), keccak256("unrig.lock.outcome"), "G-2b");
    }
}
