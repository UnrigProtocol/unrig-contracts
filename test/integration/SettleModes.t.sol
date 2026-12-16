// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Vm} from "../base/Vm.sol";
import {Live} from "../base/Live.sol";
import {
    PayIn,
    PayOut,
    ClaimItem,
    ItemKind,
    ItemResult,
    ItemStatus,
    Status,
    Mode,
    SettleRecord,
    InputKind,
    Role
} from "../../src/interfaces/UnrigTypes.sol";

/// Each settlement mode reached once through the real contracts, plus where the bonds go.
///
/// `test/unit/Settlement.t.sol` uses `MarketsStub`, where the mode is set by hand; this file checks under which
/// conditions the real Outcome produces each mode. The Outcome state machine (`Outcome._natural`) has one
/// important property: if nobody reports locally and nobody votes, the market is simply `GOV_FAILED` once
/// `E + 168h` has passed, with no SovereignVoting involvement at all. In that branch the creator's 100 bond is
/// not refunded.
///
/// How each mode is reached (none uses UMA):
///   OPTION      the creator reports, within 12 hours, an option someone bought into; no challenge
///   ZERO_WINNER the creator reports an option nobody bought into; no challenge (`wPrincipal == 0`)
///   VOID        a backup reporter reports Void during hours 12 to 108 (WP Ch.4, "5. Special Cases"); no challenge
///   GOV_FAIL    nobody reports, nobody votes; wait until after `E + 168h`
contract SettleModesTest is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant REPORTER = address(0x4E90);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant BUY = 1_000e18;
    uint256 constant BOND = 100e18; // WP Ch.3: each bond is 100

    uint40 START;
    uint40 END;

    /// All ten markets are created and bought into in setUp: once time moves past `startTime`, creating a market
    /// reverts with `StartInPast`, so a test cannot create one midway (mids 6 to 9 are for the four no-report tests)
    uint256[10] public mids;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        fund(BOB);
        fund(CAROL);
        fund(REPORTER);
        START = uint40(T0);
        END = uint40(T0 + 30 days);
        for (uint256 k = 0; k < 10; ++k) {
            mids[k] = _mk();
        }
    }

    /// Creates a four-option market with buys on options 0 and 1 only (nobody buys 2 or 3)
    function _mk() internal returns (uint256 mid) {
        mid = createMarket(CREATOR, 0, START, END, 4);
        vm.prank(BOB);
        markets.buyIn(mid, 0, BUY, address(0), PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(mid, 1, 2 * BUY, address(0), PayIn.STABLE);
    }

    function _mode(uint256 mid) internal view returns (uint8) {
        (SettleRecord memory r,,) = settlement.record(mid);
        return r.mode;
    }

    function _status(uint256 mid) internal view returns (uint8 st) {
        (st,,,) = outcome.resolution(mid);
    }

    /// Claims one item and reports a revert separately from "claimed 0":
    /// a check that only looks at "balance unchanged" also sees 0 when the whole call reverts, so it would pass
    /// either way.
    function _claim(address who, uint8 kind, uint256 mid) internal returns (bool ok, uint256 stableGot, bytes4 sel) {
        ClaimItem[] memory items = new ClaimItem[](1);
        // `_wellFormed`: POSITION without a promoter, BOND and CREATOR_FEE all take a = b = 0
        items[0] = ClaimItem(kind, mid, 0, 0);
        uint256 b0 = stable.balanceOf(who);
        bytes memory ret;
        vm.prank(who);
        (ok, ret) = address(settlement)
            .call(
                abi.encodeWithSignature(
                    "claim((uint8,uint256,uint256,uint256)[],(bool,bool))", items, PayOut(false, false)
                )
            );
        stableGot = stable.balanceOf(who) - b0;
        if (!ok && ret.length >= 4) {
            assembly { sel := mload(add(ret, 0x20)) }
        }
    }

    /// The correct way to assert "this account gets nothing on this item": the whole call reverts with
    /// `NothingToClaim`. Asserting "balance unchanged" is not enough: any other revert leaves the balance
    /// unchanged too.
    function _assertNothingOwed(address who, uint8 kind, uint256 mid, string memory why) internal {
        (bool ok, uint256 got, bytes4 sel) = _claim(who, kind, mid);
        assertFalse(ok, why);
        assertEq(bytes32(sel), bytes32(bytes4(keccak256("NothingToClaim()"))), "the revert is NothingToClaim");
        assertEq(got, 0, "not a single wei moved");
    }

    function _assertGot(address who, uint8 kind, uint256 mid, uint256 want, string memory why) internal {
        (bool ok, uint256 got,) = _claim(who, kind, mid);
        assertTrue(ok, "this claim should have paid out");
        assertEq(got, want, why);
    }

    /// `previewClaim` never reverts; checked in every mode
    function _previewNeverReverts(address who, uint256 mid) internal view {
        for (uint8 k = 0; k < 5; ++k) {
            ClaimItem[] memory items = new ClaimItem[](1);
            items[0] = ClaimItem(k, mid, 0, 0);
            (bool ok,) = address(settlement)
                .staticcall(
                    abi.encodeWithSignature(
                        "previewClaim(address,(uint8,uint256,uint256,uint256)[],(bool,bool))",
                        who,
                        items,
                        PayOut(false, false)
                    )
                );
            assertTrue(ok, "previewClaim must not revert");
        }
    }

    // ══════════════ Each mode reached once ══════════════

    /// OPTION: the creator reports an option someone bought into
    function test_mode_OPTION() public {
        uint256 mid = mids[0];
        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        outcome.report(mid, 0, PayIn.STABLE);
        vm.warp(uint256(END) + 14 hours);
        assertEq(uint256(_status(mid)), uint256(uint8(Status.LOCKED)), "LOCKED");

        (bool paid,,) = _claim(BOB, uint8(ItemKind.POSITION), mid);
        assertTrue(paid, "this claim really paid out (otherwise settlement never ran and the next check is vacuous)");
        assertEq(uint256(_mode(mid)), uint256(uint8(Mode.OPTION)), "OPTION");
        _previewNeverReverts(BOB, mid);
    }

    /// ZERO_WINNER: the creator reports an option nobody bought into
    function test_mode_ZERO_WINNER() public {
        uint256 mid = mids[1];
        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        outcome.report(mid, 2, PayIn.STABLE); // nobody ever bought option 2
        vm.warp(uint256(END) + 14 hours);
        assertEq(uint256(_status(mid)), uint256(uint8(Status.LOCKED)), "LOCKED");

        // With zero winners traders get 0 (WP Ch.4, "5. Special Cases"), so a POSITION claim used to trigger
        // settlement would revert with nothing claimable in the batch; claim the creator fee instead, which is paid
        // in both OPTION and ZERO_WINNER
        (bool paid,,) = _claim(CREATOR, uint8(ItemKind.CREATOR_FEE), mid);
        assertTrue(paid, "creator fee claimed (this is what triggers settlement)");
        assertEq(uint256(_mode(mid)), uint256(uint8(Mode.ZERO_WINNER)), "ZERO_WINNER");
        _assertNothingOwed(BOB, uint8(ItemKind.POSITION), mid, "zero winners: traders get nothing");
        (SettleRecord memory r,,) = settlement.record(mid);
        assertEq(r.D, 0, "zero winners: distributable profit recorded as 0");
        assertEq(r.Gw, 0, "winner weight is 0 too");
        assertEq(r.uB, 0, "the traders' $UNRIG share goes to the treasury; recorded as 0");
        _previewNeverReverts(BOB, mid);
    }

    /// VOID: a backup reporter reports Void during hours 12 to 108
    function test_mode_VOID() public {
        uint256 mid = mids[2];
        vm.warp(uint256(END) + 20 hours); // past the Creator Exclusive Reporting Period
        vm.prank(REPORTER);
        outcome.report(mid, 4, PayIn.STABLE); // option == n == 4 is Void
        vm.warp(uint256(END) + 20 hours + 12 hours + 1);
        (uint8 st, uint8 res,,) = outcome.resolution(mid);
        assertEq(uint256(st), uint256(uint8(Status.LOCKED)), "LOCKED");
        assertEq(uint256(res), 4, "the result is Void");

        (bool paid,,) = _claim(BOB, uint8(ItemKind.POSITION), mid);
        assertTrue(paid, "this claim really paid out (otherwise settlement never ran and the next check is vacuous)");
        assertEq(uint256(_mode(mid)), uint256(uint8(Mode.VOID)), "VOID");
        _previewNeverReverts(BOB, mid);
    }

    /// GOV_FAIL: nobody reports and nobody votes; once `E + 168h` has passed it is a governance failure.
    /// No SovereignVoting involvement is needed: `tallyOf` reads all zeros and `govFailed(0, false)` is true.
    function test_mode_GOV_FAIL_needs_nothing_but_time() public {
        uint256 mid = mids[3];
        vm.warp(uint256(END) + 1 hours);
        assertEq(uint256(_status(mid)), uint256(uint8(Status.RESOLVING)), "still resolving");
        vm.warp(uint256(END) + 168 hours + 1);
        assertEq(uint256(_status(mid)), uint256(uint8(Status.GOV_FAILED)), "governance failure from time alone");

        (bool paid,,) = _claim(BOB, uint8(ItemKind.POSITION), mid);
        assertTrue(paid, "this claim really paid out (otherwise settlement never ran and the next check is vacuous)");
        assertEq(uint256(_mode(mid)), uint256(uint8(Mode.GOV_FAIL)), "GOV_FAIL");
        _previewNeverReverts(BOB, mid);
    }

    /// Puts the market in a state with bond holders where local resolution can never lock.
    ///
    /// The timing is strict: `Outcome._lockOf` locks once there is a report, it is not contested and the deadline
    /// has passed; `closingChallenge` is only open in the Closing Challenge Period `[E+108h, E+120h)`, requires the
    /// market to still be resolving, and requires a report made before hour 108 (a precondition the whitepaper does
    /// not state; see docs/known-issues.md).
    /// So a creator report at E+1h does not work: it locks at E+13h and the Closing Challenge Period is never reached.
    /// Instead the backup report goes in at E+107h (deadline E+119h, so the market is still resolving during the
    /// Closing Challenge Period), and at E+110h `closingChallenge` switches to another option. Once `contested` is
    /// set, the market can never lock locally.
    function _contestIntoGovFail(uint256 mid) internal {
        vm.warp(uint256(END) + 107 hours);
        vm.prank(REPORTER);
        outcome.report(mid, 0, PayIn.STABLE); // backup report, pays 100

        vm.warp(uint256(END) + 110 hours);
        vm.prank(BOB);
        outcome.closingChallenge(mid, 1, PayIn.STABLE); // closing challenge on another option: sets contested, pays 100
    }

    // ══════════════ Bonds ══════════════

    /// GOV_FAIL: the creator's 100 is not refunded (WP Ch.4, "Timeline Overview"; WP Ch.5, "Governance Failure":
    /// only the 100 paid at creation is forfeited), while everyone who joined the bond pool later is refunded at
    /// face value.
    ///
    /// Local path to this branch (`_contestIntoGovFail`): a backup report → during the Closing Challenge Period
    /// someone joins the bond pool of a different option (a challenge) → local resolution cannot lock → nobody
    /// votes by `E + 168h` → governance failure.
    /// An implementation whose `GOV_FAIL` branch in `Settlement._entitledBond` also pays `creatorBond` hands the
    /// creator back the 100 that `Settlement._compute` has already sent to the Protocol Treasury
    /// (`creatorBondToTreasury = BOND`), so the bond pool pays out more than it holds. This test catches that defect.
    function test_bond_GOV_FAIL_creator_100_is_forfeited() public {
        uint256 mid = mids[5];
        _contestIntoGovFail(mid);
        vm.warp(uint256(END) + 168 hours + 1);
        assertEq(uint256(_status(mid)), uint256(uint8(Status.GOV_FAILED)), "precondition: governance failure");

        // "not refunded" = the whole call reverts with NothingToClaim, not "the balance happens to be unchanged"
        _assertNothingOwed(CREATOR, uint8(ItemKind.BOND), mid, "the creator posted no other bond");
        _assertNothingOwed(
            CREATOR, uint8(ItemKind.CREATOR_BOND), mid, "the creator's 100 is not refunded (CREATOR_BOND item)"
        );
        _assertGot(REPORTER, uint8(ItemKind.BOND), mid, BOND, "positive control: backup reporter gets face value");
        _assertGot(BOB, uint8(ItemKind.BOND), mid, BOND, "positive control: closing challenger gets face value");

        assertEq(uint256(_mode(mid)), uint256(uint8(Mode.GOV_FAIL)), "GOV_FAIL");
        _previewNeverReverts(CREATOR, mid);
    }

    // ═════ No-report markets: the creator's 100 goes to the treasury (WP Ch.4, "Bond Pool Settlement Rules") ═════
    //
    // In a market with no report before hour 108, a closing challenge reverts with NoReportBeforeClosingChallenge
    // (a precondition the whitepaper does not state; see docs/known-issues.md), so every option's bond shares are 0
    // (the creator's 100 is counted only in bondEntries and is not bound to an option). Under any final result the
    // 100 therefore goes to the treasury: OPTION, ZERO_WINNER and VOID through bondToTreasury (Paid role 14
    // BOND_FORFEIT), GOV_FAIL through creatorBondToTreasury (role 15 CREATOR_BOND_FORFEIT).
    // Each test captures the Paid to the treasury in the claim that triggers settlement, and checks that the
    // creator's BOND claim is refused with NothingToClaim.

    /// Precondition: at 110h a closing challenge is refused with NoReportBeforeClosingChallenge, so this market
    /// really has no bond shares at all
    function _closingChallengeRefusedForNoReport(uint256 mid) internal {
        vm.warp(uint256(END) + 110 hours);
        vm.prank(BOB);
        (bool ok, bytes memory ret) = address(outcome)
            .call(abi.encodeWithSignature("closingChallenge(uint256,uint8,uint8)", mid, uint8(1), uint8(PayIn.STABLE)));
        bytes4 sel;
        if (ret.length >= 4) {
            assembly { sel := mload(add(ret, 0x20)) }
        }
        assertTrue(
            !ok && sel == bytes4(keccak256("NoReportBeforeClosingChallenge()")),
            "precondition: closing challenge refused in a no-report market (NoReportBeforeClosingChallenge)"
        );
    }

    /// Nobody reports; UMA locks `option` (REPORTER pays the OOv3 bond itself; that is UMA's money and does not
    /// enter the bond pool)
    function _lockByUma(uint256 mid, uint8 option) internal {
        vm.prank(REPORTER);
        outcome.initiateUma{value: MIN_BOND}(mid, option);
        (,,, bytes32 id) = outcome.umaRequest(mid, option);
        oo.resolve(id, true);
        assertEq(uint256(_status(mid)), uint256(uint8(Status.LOCKED)), "precondition: locked by UMA");
    }

    /// In the claim that triggers settlement: count and total of the Paid events to the treasury with role `role`
    /// (the token must be stable)
    function _treasuryPaid(Vm.Log[] memory logs, uint256 mid, uint8 role)
        internal
        view
        returns (uint256 n, uint256 amount)
    {
        bytes32 TOP = keccak256("Paid(uint256,address,uint8,address,uint256)");
        for (uint256 i = 0; i < logs.length; ++i) {
            Vm.Log memory g = logs[i];
            if (g.emitter != address(markets) || g.topics.length < 3 || g.topics[0] != TOP) continue;
            if (uint256(g.topics[1]) != mid || address(uint160(uint256(g.topics[2]))) != TREASURY) continue;
            (uint8 r, address tok, uint256 amt) = abi.decode(g.data, (uint8, address, uint256));
            if (r != role) continue;
            assertEq(tok, address(stable), "bond paid out in stable");
            ++n;
            amount += amt;
        }
    }

    /// OPTION (UMA locks option 0, which has buyers): the creator's 100 goes to the treasury via bondToTreasury
    /// (role 14). No result was submitted (WP Ch.4, "Bond Pool Settlement Rules").
    function test_bond_no_report_OPTION_creator_100_to_treasury() public {
        uint256 mid = mids[6];
        _closingChallengeRefusedForNoReport(mid);
        _lockByUma(mid, 0);
        vm.recordLogs();
        (bool paid,,) = _claim(BOB, uint8(ItemKind.POSITION), mid);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(paid, "BOB's position claim paid out (this is what triggers settlement)");
        assertEq(uint256(_mode(mid)), uint256(uint8(Mode.OPTION)), "OPTION");
        (uint256 n, uint256 amt) = _treasuryPaid(logs, mid, uint8(Role.BOND_FORFEIT));
        assertTrue(n == 1 && amt == BOND, "no result submitted: the creator's 100 goes to the treasury (BOND_FORFEIT)");
        _assertNothingOwed(CREATOR, uint8(ItemKind.BOND), mid, "the creator posted no other bond");
        _assertNothingOwed(
            CREATOR, uint8(ItemKind.CREATOR_BOND), mid, "the creator's 100 is not refunded (CREATOR_BOND item)"
        );
    }

    /// ZERO_WINNER (UMA locks option 2, which nobody bought): also to the treasury via bondToTreasury (role 14)
    function test_bond_no_report_ZERO_WINNER_creator_100_to_treasury() public {
        uint256 mid = mids[7];
        _closingChallengeRefusedForNoReport(mid);
        _lockByUma(mid, 2);
        vm.recordLogs();
        (bool paid,,) = _claim(CREATOR, uint8(ItemKind.CREATOR_FEE), mid); // traders get 0; creator fee triggers it
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(paid, "creator fee claimed (this is what triggers settlement)");
        assertEq(uint256(_mode(mid)), uint256(uint8(Mode.ZERO_WINNER)), "ZERO_WINNER");
        (uint256 n, uint256 amt) = _treasuryPaid(logs, mid, uint8(Role.BOND_FORFEIT));
        assertTrue(n == 1 && amt == BOND, "the creator's 100 goes to the treasury (BOND_FORFEIT)");
        _assertNothingOwed(CREATOR, uint8(ItemKind.BOND), mid, "the creator posted no other bond");
        _assertNothingOwed(
            CREATOR, uint8(ItemKind.CREATOR_BOND), mid, "the creator's 100 is not refunded (CREATOR_BOND item)"
        );
    }

    /// VOID (UMA locks Void, i.e. option 4): also to the treasury via bondToTreasury (role 14)
    function test_bond_no_report_VOID_creator_100_to_treasury() public {
        uint256 mid = mids[8];
        _closingChallengeRefusedForNoReport(mid);
        _lockByUma(mid, 4);
        vm.recordLogs();
        (bool paid,,) = _claim(BOB, uint8(ItemKind.POSITION), mid);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(paid, "BOB got his principal back (this is what triggers settlement)");
        assertEq(uint256(_mode(mid)), uint256(uint8(Mode.VOID)), "VOID");
        (uint256 n, uint256 amt) = _treasuryPaid(logs, mid, uint8(Role.BOND_FORFEIT));
        assertTrue(n == 1 && amt == BOND, "the creator's 100 goes to the treasury (BOND_FORFEIT)");
        _assertNothingOwed(CREATOR, uint8(ItemKind.BOND), mid, "the creator posted no other bond");
        _assertNothingOwed(
            CREATOR, uint8(ItemKind.CREATOR_BOND), mid, "the creator's 100 is not refunded (CREATOR_BOND item)"
        );
    }

    /// GOV_FAIL (nobody reports, nobody votes, 168h passes): the creator's 100 goes to the treasury via
    /// creatorBondToTreasury (role 15)
    function test_bond_no_report_GOV_FAIL_creator_100_to_treasury() public {
        uint256 mid = mids[9];
        _closingChallengeRefusedForNoReport(mid);
        vm.warp(uint256(END) + 168 hours + 1);
        assertEq(uint256(_status(mid)), uint256(uint8(Status.GOV_FAILED)), "precondition: governance failure");
        vm.recordLogs();
        (bool paid,,) = _claim(BOB, uint8(ItemKind.POSITION), mid);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(paid, "BOB got his principal back (this is what triggers settlement)");
        assertEq(uint256(_mode(mid)), uint256(uint8(Mode.GOV_FAIL)), "GOV_FAIL");
        (uint256 n, uint256 amt) = _treasuryPaid(logs, mid, uint8(Role.CREATOR_BOND_FORFEIT));
        assertTrue(n == 1 && amt == BOND, "the creator's 100 goes to the treasury (CREATOR_BOND_FORFEIT)");
        _assertNothingOwed(CREATOR, uint8(ItemKind.BOND), mid, "the creator posted no other bond");
        _assertNothingOwed(
            CREATOR, uint8(ItemKind.CREATOR_BOND), mid, "the creator's 100 is not refunded (CREATOR_BOND item)"
        );
    }

    /// `previewClaim` never reverts in any mode, including before settlement
    function test_preview_never_reverts_before_settlement() public {
        uint256 mid = mids[0];
        _previewNeverReverts(BOB, mid); // market still open
        vm.warp(uint256(END) + 1 hours);
        _previewNeverReverts(BOB, mid); // resolving
        vm.warp(uint256(END) + 168 hours + 1);
        _previewNeverReverts(BOB, mid); // governance failure, not yet settled
        _previewNeverReverts(address(0xDEAD), mid); // an unrelated account
        _previewNeverReverts(BOB, 99999); // a market that does not exist
    }
}
