// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Vm} from "../base/Vm.sol";
import {Token} from "../../src/Token.sol";
import {MarketFactory} from "../../src/MarketFactory.sol";
import {PayIn, MarketMeta} from "../../src/interfaces/UnrigTypes.sol";

/// A revert inside a constructor surfaces in the test's own frame, where `vm.expectRevert` cannot catch it (the
/// cheatcode only applies to the next CALL); Foundry then reports the test as passing and skips every line after it.
/// `try new Token(...)` does not work either (dynamic linking rewrites `new` into a `vm.deployCode` cheatcode call).
/// The only way is to deploy from inside an external call. Same pattern as `AdDeployer` in `Admin.t.sol`.
contract TokDeployer {
    function deploy(address o, address e, address tr, address g) external returns (Token) {
        return new Token(o, e, tr, g);
    }
}

/// The version gate in `MarketFactory.createMarket` reads only `Admin.newMarketsStopped()` and
/// `Token.minterStatus(MARKETS)`, before any parameter check, so this test needs no real Markets.
contract CreateGateAdmin {
    function newMarketsStopped() external pure returns (bool) {
        return false;
    }
}

/// Positive control: a contract that really has `renounceOwnership()`.
/// Without it, the "no such selector in Token's runtime code" test might pass only because the scan is broken.
contract HasRenounce {
    address public owner_;

    constructor() {
        owner_ = msg.sender;
    }

    function renounceOwnership() external {
        owner_ = address(0);
    }
}

/// Token tests and invariants.
///
/// Covers:
///   - the ten cases for revoking the last pending entry;
///   - T1–T11 (every Token-side invariant);
///   - zero-amount calls by a non-minter emit no events; `release(1)` reverts `ExceedsHeld(1, 0)`;
///   - no `renounceOwnership()` selector in the runtime code, with a positive control.
///
/// Token is the only permanent contract in the system (each version replaces Admin, Markets, Settlement, ...;
/// only Token stays), so a bug in it can never be fixed.
contract TokenTest is TestBase {
    Token t;

    // Constructor arguments: (owner, ecosystemFund, earlyRewards, genesisMinter). Mind the constant names: FUND is
    // the Ecosystem Fund (receives the 2.5B premint) and TREASURY is EarlyRewards (the only address that may call
    // mintEarlyRewards).
    address constant FUND = address(0xEA41);
    address constant TREASURY = address(0x7A5E);
    address constant GENESIS = address(0x6E00);
    address constant M1 = address(0x1111);
    address constant M2 = address(0x2222);
    address constant STRANGER = address(0x5AAA);
    address constant SINK = address(0x5111);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant REG = 168 hours;
    uint256 constant MARKET_MINT_CAP = 42_500_000_000e18;
    // The only premint: 2.5B to the Ecosystem Fund (WP Ch.6, "Total Supply and Issuance" and "Ecosystem Fund").
    uint256 constant FUND_SUPPLY = 2_500_000_000e18;
    uint256 constant HARD_CAP = 50_000_000_000e18;

    uint40 DEPLOY;

    // This test contract is the owner
    event MinterRegistered(uint256 indexed index, address indexed minter, uint40 effectiveAt);
    event MinterRevoked(uint256 indexed index, address indexed minter);
    event Reserved(address indexed minter, uint256 requested, uint256 got, uint256 heldAfter);
    event Released(address indexed minter, uint256 amount, uint256 heldAfter);
    event MarketMinted(address indexed minter, address indexed to, uint256 amount);

    function setUp() public {
        vm.warp(T0);
        DEPLOY = uint40(T0);
        t = new Token(address(this), FUND, TREASURY, GENESIS);
    }

    // ===== Revoking the last pending entry: ten cases =====

    /// (1) Register M1 (index 1) at `t`; revoking at `t + 168h − 1` succeeds
    function test_revoke_01_before_effective() public {
        t.registerMinter(M1);
        assertEq(t.minterCount(), 2, "two entries after registering");

        // Read the effective time back from the chain before comparing: `assertTrue(eff == uint40(T0 + REG))` is
        // x == x with no on-chain read at all, and stays green whatever `REG_DELAY` is changed to.
        (address m0, uint40 eff) = t.minterAt(1);
        assertEq(m0, M1, "before revoke: entry 1 is M1");
        assertEq(uint256(eff), T0 + REG, "before revoke: effective time = registration time + 168h");
        (,, uint40 ea0,,) = t.minterStatus(M1);
        assertEq(uint256(ea0), uint256(eff), "both reads give the same value");

        vm.warp(T0 + REG - 1);
        vm.expectEmit(true, true, false, true);
        emit MinterRevoked(1, M1);
        t.revokePendingMinter(1);

        assertEq(t.minterCount(), 1, "after revoke only the genesis entry remains");
        (address m, uint40 e) = t.minterAt(1);
        assertEq(m, address(0), "minterAt(1) is all zeros");
        assertEq(uint256(e), 0, "minterAt(1) is all zeros");
        (bool reg, uint32 idx, uint40 ea, bool effNow, uint256 held) = t.minterStatus(M1);
        assertFalse(reg, "minterStatus(M1) is all zeros");
        assertEq(uint256(idx), 0, "idx");
        assertEq(uint256(ea), 0, "effectiveAt");
        assertFalse(effNow, "effective");
        assertEq(held, 0, "held");
    }

    /// (2) Revoking at `t + 168h` reverts `MinterAlreadyEffective(1, t + 168h)`: the boundary counts as effective
    function test_revoke_02_at_effective_reverts() public {
        t.registerMinter(M1);
        uint40 eff = uint40(T0 + REG);
        vm.warp(T0 + REG);
        vm.expectRevert(abi.encodeWithSignature("MinterAlreadyEffective(uint256,uint40)", uint256(1), eff));
        t.revokePendingMinter(1);
    }

    /// (3) Revoking entry 0 reverts `MinterAlreadyEffective(0, deploy time)`: it is effective from construction and
    /// can never be revoked
    function test_revoke_03_index0_never() public {
        vm.expectRevert(abi.encodeWithSignature("MinterAlreadyEffective(uint256,uint40)", uint256(0), DEPLOY));
        t.revokePendingMinter(0);
    }

    /// (4) Register M1 then M2 (both pending): revoking 1 reverts `NotLastEntry(1, 3)`; revoking 2 then 1 both succeed
    function test_revoke_04_only_last_and_backwards() public {
        t.registerMinter(M1);
        t.registerMinter(M2);
        assertEq(t.minterCount(), 3, "genesis + two");

        vm.expectRevert(abi.encodeWithSignature("NotLastEntry(uint256,uint256)", uint256(1), uint256(3)));
        t.revokePendingMinter(1);

        t.revokePendingMinter(2);
        assertEq(t.minterCount(), 2, "M2 revoked");
        t.revokePendingMinter(1);
        assertEq(t.minterCount(), 1, "revoking backwards removes both");
    }

    /// (5) A call by a non-owner reverts `NotOwner()`
    function test_revoke_05_not_owner() public {
        t.registerMinter(M1);
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSignature("NotOwner()"));
        t.revokePendingMinter(1);
    }

    /// (6) Before the revoke, `reserve` by M1 reverts `MinterNotEffective(eff)`; after it, `NotMinter()`. The two
    /// errors must not be mixed up
    function test_revoke_06_reserve_errors_do_not_mix() public {
        t.registerMinter(M1);
        uint40 eff = uint40(T0 + REG);

        vm.prank(M1);
        vm.expectRevert(abi.encodeWithSignature("MinterNotEffective(uint40)", eff));
        t.reserve(1e18);

        t.revokePendingMinter(1);

        vm.prank(M1);
        vm.expectRevert(abi.encodeWithSignature("NotMinter()"));
        t.reserve(1e18);
    }

    /// (7) Re-register M1 after the revoke: it gets index 1 again (the index is reused), and
    /// `effectiveAt = new registration time + 168h`
    function test_revoke_07_reregister_reuses_index() public {
        t.registerMinter(M1);
        t.revokePendingMinter(1);

        vm.warp(T0 + 10 days);
        vm.expectEmit(true, true, false, true);
        emit MinterRegistered(1, M1, uint40(T0 + 10 days + REG));
        t.registerMinter(M1);

        (address m, uint40 e) = t.minterAt(1);
        assertEq(m, M1, "index 1 is reused");
        assertEq(uint256(e), T0 + 10 days + REG, "effective time follows the new registration");
        (, uint32 idx,,,) = t.minterStatus(M1);
        assertEq(uint256(idx), 1, "minterStatus index is back to 1 as well");
    }

    /// (9) `totalHeld()` is unchanged across the revoke and T2 holds; creating a market through the Factory for the
    /// revoked version reverts `VersionNotEffective(0)`
    ///
    /// (Case (8), the combined test "a pending entry caps nothing; a revoke leaves no stale cache", is in
    /// `test/unit/QuotaCells.t.sol`.)
    function test_revoke_09_totalHeld_and_factory_gate() public {
        CreateGateAdmin admin = new CreateGateAdmin();
        address MARKETS = address(0xAAAA); // the next version's Markets, not live yet
        MarketFactory f = new MarketFactory(MARKETS, address(admin), address(t));

        // Have the genesis minter reserve first: otherwise `held0` is always 0, the two "unchanged" checks below are
        // 0 == 0, and an implementation where `registerMinter` / `revokePendingMinter` also touch `totalHeld`
        // stays green
        vm.prank(GENESIS);
        t.reserve(6_000e18);
        uint256 held0 = t.totalHeld();
        assertEq(held0, 6_000e18, "precondition: total held amount is nonzero");

        t.registerMinter(MARKETS);
        uint40 eff = uint40(T0 + REG);

        // Registered but not yet effective: reports this entry's effective time
        vm.expectRevert(abi.encodeWithSignature("VersionNotEffective(uint40)", eff));
        _create(f);
        assertEq(t.totalHeld(), held0, "registering does not change the held amount");
        _checkT2();

        t.revokePendingMinter(1);
        // After the revoke the entry no longer exists: reports 0
        vm.expectRevert(abi.encodeWithSignature("VersionNotEffective(uint40)", uint40(0)));
        _create(f);
        assertEq(t.totalHeld(), held0, "revoking does not change the held amount either");
        _checkT2();
    }

    function _create(MarketFactory f) internal {
        string[] memory labels = new string[](2);
        labels[0] = "A";
        labels[1] = "B";
        f.createMarket(
            0,
            uint40(T0 + 1 days),
            uint40(T0 + 2 days),
            "t",
            "d",
            labels,
            PayIn.STABLE,
            MarketMeta(bytes2(0), 0, 0, new bytes2[](0), new string[](0), "")
        );
    }

    /// (10) Negative control. Requirement: deleting the `index + 1 != n` line must turn (4) red, and deleting the
    /// `minterEffective` line must turn (2) red. A test cannot edit `src/`, so this pins where each test catches the
    /// defect: (4) asserts the exact parameterized error `NotLastEntry(1, 3)` (without that check the call would
    /// either succeed or revert `MinterAlreadyEffective`), and (2) asserts a revert at exactly the boundary second
    /// (without the effectiveness check the revoke would succeed). Neither test passes on just any revert.
    function test_revoke_10_teeth_are_on_the_exact_error() public {
        t.registerMinter(M1);
        t.registerMinter(M2);

        // How (4) catches the defect: not "it reverted", but this exact error with these two arguments
        (bool ok, bytes memory ret) =
            address(t).call(abi.encodeWithSignature("revokePendingMinter(uint256)", uint256(1)));
        assertFalse(ok, "revoking the middle entry must be blocked");
        assertEq(
            keccak256(ret),
            keccak256(abi.encodeWithSignature("NotLastEntry(uint256,uint256)", uint256(1), uint256(3))),
            "the error and both arguments must match"
        );

        // How (2) catches the defect: revocable one second before the boundary, not at it; one second flips it
        vm.warp(T0 + REG - 1);
        uint256 snap = vm.snapshotState();
        t.revokePendingMinter(2);
        assertEq(t.minterCount(), 2, "revocable one second before");
        vm.revertToState(snap);

        vm.warp(T0 + REG);
        (ok,) = address(t).call(abi.encodeWithSignature("revokePendingMinter(uint256)", uint256(2)));
        assertFalse(ok, "not revocable at the boundary second");
    }

    // ===== T1–T11 =====

    /// T1 `minted() + totalHeld() <= MARKET_MINT_CAP`; `totalSupply() == FUND_SUPPLY + minted() <= HARD_CAP`
    function test_supply_caps() public {
        _checkT1();

        // With enough quota the request is granted in full (expected value from the snapshot before the call)
        uint256 av0 = t.available();
        assertTrue(av0 > 1_000e18, "precondition: plenty of quota");
        vm.prank(GENESIS);
        assertEq(t.reserve(1_000e18), 1_000e18, "a small request is granted in full");
        assertEq(t.available(), av0 - 1_000e18, "available quota drops by the same amount");
        _checkT1();
        _mintTo(GENESIS, 600e18, SINK);
        _checkT1();

        // At the quota limit `reserve` caps the request instead of reverting.
        // The expected value must come from the snapshot before the call: written as
        // `MARKET_MINT_CAP − minted − (totalHeld − got)`, `got` cancels out on both sides and only the cap constant
        // is checked, not the capping logic.
        uint256 av1 = t.available();
        assertTrue(av1 > 0, "precondition: some quota left");
        vm.prank(GENESIS);
        uint256 got = t.reserve(type(uint256).max);
        assertEq(got, av1, "a request above the available quota is capped to it");
        assertEq(t.available(), 0, "quota used up");
        _checkT1();

        // Asking again once it is used up: returns 0, no revert
        vm.prank(GENESIS);
        assertEq(t.reserve(1e18), 0, "no quota left, returns 0");
        _checkT1();
    }

    /// T2 `totalHeld() == Σ_{i < minterCount()} heldOf(minterAt(i).minter)`
    function test_totalHeld_is_the_sum() public {
        _checkT2();
        vm.prank(GENESIS);
        t.reserve(5_000e18);
        _checkT2();

        t.registerMinter(M1);
        vm.warp(T0 + REG);
        vm.prank(M1);
        t.reserve(3_000e18);
        _checkT2();

        vm.prank(GENESIS);
        t.release(1_000e18);
        _checkT2();
        _mintTo(M1, 2_000e18, SINK);
        _checkT2();
        assertTrue(t.totalHeld() > 0, "must not degenerate to 0 == 0");
    }

    /// T3 `heldOf(a)` is unchanged when `msg.sender ≠ a`.
    /// This explicitly includes `revokePendingMinter`, the only entry point that touches another address's slot
    /// (`delete minterOf[e.minter]`); it keeps T3 only because a pending entry cannot have a held amount.
    function test_heldOf_only_moves_for_the_caller() public {
        vm.prank(GENESIS);
        t.reserve(4_000e18);
        uint256 g0 = t.heldOf(GENESIS);
        assertTrue(g0 > 0, "precondition: the genesis minter has a held amount");

        t.registerMinter(M1);
        assertEq(t.heldOf(GENESIS), g0, "someone else registering does not change my held amount");

        vm.prank(STRANGER);
        (bool ok,) = address(t).call(abi.encodeWithSignature("release(uint256)", uint256(0)));
        assertTrue(ok, "zero amount returns immediately");
        assertEq(t.heldOf(GENESIS), g0, "someone else calling release does not change my held amount");

        // Revoke: touches M1's slot, and M1 is pending, so its held amount must be 0
        assertEq(t.heldOf(M1), 0, "a pending entry cannot have a held amount");
        t.revokePendingMinter(1);
        assertEq(t.heldOf(GENESIS), g0, "a revoke does not change another minter's held amount");
        assertEq(t.heldOf(M1), 0, "still 0 after the revoke");

        // Only the minter's own call changes it
        vm.prank(GENESIS);
        t.release(1_000e18);
        assertEq(t.heldOf(GENESIS), g0 - 1_000e18, "changes only on its own call");

        // ===== The part that actually tells apart whose slot is written =====
        //
        // Every successful nonzero release above comes from the genesis minter, so `msg.sender` is always the
        // genesis minter. An implementation that writes `release` back to `minterOf[_genesisMinter]` instead of
        // `minterOf[msg.sender]` would keep every assertion above green. The only call by someone else is
        // `release(0)`, which returns on its first line and writes nothing.
        //
        // Here another effective minter calls the two entry points itself, so the two slots can be told apart.
        // `Markets.exit` is exactly a non-genesis minter calling `release`.
        t.registerMinter(M1);
        vm.warp(T0 + REG);
        (,,, bool eff,) = t.minterStatus(M1);
        assertTrue(eff, "precondition: M1 is effective");

        uint256 g1 = t.heldOf(GENESIS);
        uint256 th1 = t.totalHeld();
        assertTrue(g1 > 0, "precondition: the genesis minter still has a held amount (otherwise below is 0 == 0)");

        vm.prank(M1);
        uint256 got = t.reserve(3_000e18);
        assertEq(got, 3_000e18, "enough quota, granted in full");
        assertEq(t.heldOf(M1), 3_000e18, "M1's own held amount went up");
        assertEq(t.heldOf(GENESIS), g1, "M1 reserving cannot touch the genesis minter's slot");
        assertEq(t.totalHeld(), th1 + 3_000e18, "total held amount rises by the same amount");

        vm.prank(M1);
        t.release(1_200e18);
        assertEq(t.heldOf(M1), 1_800e18, "M1's own held amount went down");
        assertEq(t.heldOf(GENESIS), g1, "M1 releasing cannot touch the genesis minter's slot");
        assertEq(t.totalHeld(), th1 + 1_800e18, "total held amount falls by the same amount");

        // `releaseAndMint` writes to the same target; pin it too
        _mintTo(M1, 800e18, SINK);
        assertEq(t.heldOf(M1), 1_000e18, "the minted part also comes out of M1's own held amount");
        assertEq(t.heldOf(GENESIS), g1, "M1 minting cannot touch the genesis minter's slot");
        assertEq(t.balanceOf(SINK), 800e18, "the tokens actually reached the recipient");
    }

    /// T4 `heldOf(a)` increases ⇒ `minterStatus(a).effective == true` in that block
    function test_held_grows_only_when_effective() public {
        t.registerMinter(M1);

        // Pending: cannot increase
        vm.warp(T0 + REG - 1);
        vm.prank(M1);
        (bool ok,) = address(t).call(abi.encodeWithSignature("reserve(uint256)", uint256(1e18)));
        assertFalse(ok, "reserve is blocked while pending");
        assertEq(t.heldOf(M1), 0, "held amount unchanged");

        // At the effective second: can increase, and effective is true at that moment
        vm.warp(T0 + REG);
        vm.prank(M1);
        t.reserve(1e18);
        (,,, bool effNow,) = t.minterStatus(M1);
        assertTrue(effNow, "effective");
        assertEq(t.heldOf(M1), 1e18, "held amount increased");
    }

    /// T5 Four properties of the registry.
    ///
    /// The last entry can be revoked while it is still pending, after which `minterAt(i)` is all zeros,
    /// so what is tested here is that effective entries never change.
    function test_registry_properties() public {
        (address m0, uint40 e0) = t.minterAt(0);
        assertEq(m0, GENESIS, "entry 0 is the genesis minter");
        assertEq(uint256(e0), uint256(DEPLOY), "entry 0's effective time == deploy block time");

        vm.warp(T0 + 1 days);
        t.registerMinter(M1);
        (address m1, uint40 e1) = t.minterAt(1);
        assertEq(uint256(e1), T0 + 1 days + REG, unicode"for i ≥ 1, effectiveAt == registration time + REG_DELAY");
        assertTrue(e0 <= e1, "effective time is non-decreasing by index");
        (, uint32 i1,,,) = t.minterStatus(m1);
        assertEq(uint256(i1), 1, "minterStatus(minterAt(i).minter).index == i");

        vm.warp(T0 + 3 days);
        t.registerMinter(M2);
        (, uint40 e2) = t.minterAt(2);
        assertTrue(e1 <= e2, "still non-decreasing");

        // Effective entries: no later write changes them
        vm.warp(T0 + 1 days + REG);
        (address a0, uint40 b0) = t.minterAt(0);
        (address a1, uint40 b1) = t.minterAt(1);
        t.revokePendingMinter(2); // revoke the entry that is not effective yet
        vm.prank(GENESIS);
        t.reserve(1e18);
        t.registerMinter(address(0x3333));
        (address a0b, uint40 b0b) = t.minterAt(0);
        (address a1b, uint40 b1b) = t.minterAt(1);
        assertEq(a0b, a0, "effective entry unchanged");
        assertEq(uint256(b0b), uint256(b0), "effective entry unchanged");
        assertEq(a1b, a1, "effective entry unchanged");
        assertEq(uint256(b1b), uint256(b1), "effective entry unchanged");
    }

    /// T6 Given `Σamt ≤ r ≤ heldOf(msg.sender)` and `amt[k] > 0 ⇒ to[k] ≠ 0`,
    /// `releaseAndMint` does not revert for any other storage state
    function testFuzz_releaseAndMint_does_not_revert(uint256 r, uint256 a0, uint256 a1, uint256 a2) public {
        vm.prank(GENESIS);
        t.reserve(1_000_000e18);
        uint256 held = t.heldOf(GENESIS);

        r = bound(r, 0, held);
        a0 = bound(a0, 0, r);
        a1 = bound(a1, 0, r - a0);
        a2 = bound(a2, 0, r - a0 - a1);

        address[3] memory to = [SINK, FUND, TREASURY];
        uint256[3] memory amt = [a0, a1, a2];
        vm.prank(GENESIS);
        (bool ok,) =
            address(t).call(abi.encodeWithSignature("releaseAndMint(uint256,address[3],uint256[3])", r, to, amt));
        assertTrue(ok, "must not revert when the preconditions hold");
        _checkT1();
        _checkT2();
    }

    /// The saturating-add branch: when the `amt` values sum past overflow, the error must be `ReserveMismatch`, not an
    /// arithmetic panic
    function test_saturating_sum_reports_mismatch() public {
        vm.prank(GENESIS);
        t.reserve(1_000e18);
        address[3] memory to = [SINK, SINK, SINK];
        uint256[3] memory amt = [type(uint256).max, uint256(1), uint256(0)];
        vm.prank(GENESIS);
        (bool ok, bytes memory ret) = address(t)
            .call(abi.encodeWithSignature("releaseAndMint(uint256,address[3],uint256[3])", uint256(1_000e18), to, amt));
        assertFalse(ok, "must be blocked");
        assertEq(
            bytes4(ret[0]) | (bytes4(ret[1]) >> 8) | (bytes4(ret[2]) >> 16) | (bytes4(ret[3]) >> 24),
            bytes4(keccak256("ReserveMismatch(uint256,uint256,uint256)")),
            "reports ReserveMismatch, not an arithmetic overflow panic"
        );
    }

    /// T7 When `effective` is true, `reserve(any req)` does not revert and
    /// `got == min(req, available() before the call)`
    function testFuzz_reserve_is_min_and_never_reverts(uint256 req, uint256 pre) public {
        // Use up part of the quota first so available is not always full
        pre = bound(pre, 0, MARKET_MINT_CAP / 2);
        if (pre > 0) {
            vm.prank(GENESIS);
            t.reserve(pre);
        }
        uint256 availBefore = t.available();

        vm.prank(GENESIS);
        (bool ok, bytes memory ret) = address(t).call(abi.encodeWithSignature("reserve(uint256)", req));
        assertTrue(ok, "reserve by an effective minter must not revert");
        uint256 got = abi.decode(ret, (uint256));
        assertEq(got, req < availBefore ? req : availBefore, "got == min(req, available before)");
        _checkT1();
    }

    /// T8 No view reverts for any argument
    function testFuzz_views_never_revert(uint256 i, address a, address b) public {
        t.registerMinter(M1);
        _viewOk(abi.encodeWithSignature("minterAt(uint256)", i));
        _viewOk(abi.encodeWithSignature("minterStatus(address)", a));
        _viewOk(abi.encodeWithSignature("heldOf(address)", a));
        _viewOk(abi.encodeWithSignature("balanceOf(address)", a));
        _viewOk(abi.encodeWithSignature("allowance(address,address)", a, b));
        _viewOk(abi.encodeWithSignature("minterCount()"));
        _viewOk(abi.encodeWithSignature("minted()"));
        _viewOk(abi.encodeWithSignature("totalHeld()"));
        _viewOk(abi.encodeWithSignature("available()"));
        _viewOk(abi.encodeWithSignature("owner()"));
        _viewOk(abi.encodeWithSignature("totalSupply()"));
        _viewOk(abi.encodeWithSignature("REG_DELAY()"));
    }

    /// T9 Minting happens only in the constructor and `releaseAndMint`: `Σ MarketMinted.amount == minted()`;
    /// T10 the `minter` of every `Reserved / Released / MarketMinted` event is registered
    function test_mint_events_reconcile() public {
        t.registerMinter(M1);
        vm.warp(T0 + REG);

        vm.recordLogs();
        vm.prank(GENESIS);
        t.reserve(10_000e18);
        vm.prank(M1);
        t.reserve(4_000e18);
        _mintTo(GENESIS, 6_000e18, SINK);
        _mintTo(M1, 1_500e18, FUND);
        vm.prank(GENESIS);
        t.release(500e18);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 sumMinted;
        uint256 nAccount;
        bytes32 TOP_MINTED = keccak256("MarketMinted(address,address,uint256)");
        bytes32 TOP_RESERVED = keccak256("Reserved(address,uint256,uint256,uint256)");
        bytes32 TOP_RELEASED = keccak256("Released(address,uint256,uint256)");
        for (uint256 k = 0; k < logs.length; ++k) {
            if (logs[k].emitter != address(t)) continue;
            bytes32 top = logs[k].topics[0];
            if (top != TOP_MINTED && top != TOP_RESERVED && top != TOP_RELEASED) continue;
            address minter = address(uint160(uint256(logs[k].topics[1])));
            (bool reg,,,,) = t.minterStatus(minter);
            assertTrue(reg, "T10: the emitting minter must be registered");
            ++nAccount;
            if (top == TOP_MINTED) sumMinted += abi.decode(logs[k].data, (uint256));
        }
        assertTrue(nAccount >= 5, "this sequence did emit ledger events");
        assertEq(sumMinted, t.minted(), unicode"T9: Σ MarketMinted.amount == minted()");
        assertEq(t.totalSupply(), FUND_SUPPLY + t.minted(), "T9: only the constructor and releaseAndMint mint");
    }

    /// T11 `owner() ≠ 0` always holds, and owner is immutable after construction.
    ///
    /// Nonzero-ness comes from two halves, each pinned separately:
    ///   · the constructor's `if (owner_ == address(0)) revert ZeroAddress();`, pinned by the first call in
    ///     `test_token_ctor_zero_address_guards`;
    ///   · `_owner` is `immutable`, so a second assignment after construction does not even compile.
    /// This test measures the two combined: after going through every write entry point, owner has not moved.
    function test_owner_never_zero_and_immutable() public {
        assertEq(t.owner(), address(this), "owner");
        assertTrue(t.owner() != address(0), "owner is nonzero");

        // The two owner entry points plus one ledger entry point that is not owner-only, one by one
        t.registerMinter(M1);
        assertEq(t.owner(), address(this), "after registerMinter");
        t.registerMinter(M2);
        t.revokePendingMinter(t.minterCount() - 1);
        assertEq(t.owner(), address(this), "after revokePendingMinter");
        vm.prank(GENESIS);
        t.reserve(1_000e18);
        assertEq(t.owner(), address(this), "after reserve");

        // However far time moves, it does not change
        vm.warp(block.timestamp + 3650 days);
        assertEq(t.owner(), address(this), "still the same ten years later");
        assertTrue(t.owner() != address(0), "owner is always nonzero");
    }

    // ===== No renounceOwnership =====

    /// Checks both layers: calling it reverts with no return data, and the runtime code has no such selector.
    /// The positive control is a contract that really has `renounceOwnership()`; without it the scan could be broken.
    function test_Xd_no_renounce_ownership() public {
        bytes4 SEL = bytes4(keccak256("renounceOwnership()"));
        assertEq(bytes32(SEL), bytes32(bytes4(0x715018a6)), "the selector is 0x715018a6");

        (bool ok, bytes memory ret) = address(t).call(abi.encodeWithSelector(SEL));
        assertFalse(ok, "the call reverts");
        assertEq(ret.length, 0, "with no return data (the function does not exist)");

        assertFalse(_hasSelector(address(t).code, SEL), "no such selector in Token's runtime code");

        // Positive control: on a contract that has the function, the scan must find it
        HasRenounce h = new HasRenounce();
        assertTrue(_hasSelector(address(h).code, SEL), "positive control: the scan does find it");
        h.renounceOwnership();
        assertEq(h.owner_(), address(0), "positive control: that contract really can zero its owner");
    }

    // ===== The whole ownership-transfer family is absent from the runtime code =====

    /// Without this test, someone adding this family later, following the usual "ownership should be
    /// transferable" pattern, would not be flagged by anything.
    ///
    /// Two independent criteria (the selector constant may be optimized away while the function remains, and vice
    /// versa): the call reverts with empty returndata, and the runtime code does not contain the selector.
    /// Asserting only `ok == false` misses a guarded `transferOwnership`, which also reverts for a stranger.
    /// Token has no `fallback`, so an unknown selector always gives an empty revert.
    ///
    /// The compile-time guarantee is stronger than this test: `_owner` is `immutable`, so a setter cannot be
    /// written. This test is the second line of defense.
    function test_transfer_ownership_family_is_gone_from_the_runtime() public {
        // Pass an extra address argument: for the two no-argument functions the solc dispatcher ignores trailing
        // calldata, so one encoding works for all three signatures; `transferOwnership(address)` needs it.
        string[3] memory sigs = ["transferOwnership(address)", "acceptOwnership()", "pendingOwner()"];
        bytes memory code = address(t).code;
        assertTrue(code.length > 0, "precondition: got the runtime code");
        uint256 n;
        for (uint256 i = 0; i < sigs.length; ++i) {
            bytes4 sel = bytes4(keccak256(bytes(sigs[i])));
            (bool ok, bytes memory ret) = address(t).call(abi.encodeWithSelector(sel, address(0)));
            assertFalse(ok, string.concat(sigs[i], " call unexpectedly succeeded"));
            assertEq(
                ret.length,
                0,
                string.concat(sigs[i], " reverted with data: the function still exists and a guard stopped it")
            );
            assertFalse(_hasSelector(code, sel), string.concat(sigs[i], " selector is still in the runtime code"));
            ++n;
        }
        assertEq(n, 3, "all three were actually tried");

        // Positive control 1: the scanner must report a selector that does exist
        assertTrue(
            _hasSelector(code, bytes4(keccak256("owner()"))), "positive control: the owner() selector is present"
        );

        // Positive control 2: the same criteria must fail on an owner entry point that still exists;
        // otherwise the three checks above might only mean "every call reverts empty".
        vm.prank(STRANGER);
        (bool ok2, bytes memory ret2) = address(t).call(abi.encodeWithSignature("registerMinter(address)", M1));
        assertFalse(ok2, "positive control: registerMinter by a stranger also reverts");
        assertTrue(
            ret2.length > 0,
            "positive control: but it carries NotOwner data; this is what an existing function looks like"
        );
    }

    // ===== Non-minters and zero-amount entry points =====

    /// A non-minter calling `release(0)` or `releaseAndMint(0, …, [0,0,0])` emits no events;
    /// `release(1)` reverts `ExceedsHeld(1, 0)`
    function test_Xh_non_minter_zero_calls() public {
        vm.recordLogs();
        vm.prank(STRANGER);
        t.release(0);
        address[3] memory to = [address(0), address(0), address(0)];
        uint256[3] memory amt = [uint256(0), 0, 0];
        vm.prank(STRANGER);
        t.releaseAndMint(0, to, amt);
        // Same for `reserve(0)` (`UnrigMintLedger.reserve` returns 0 at once on a zero amount)
        vm.prank(GENESIS);
        t.reserve(0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 n;
        for (uint256 k = 0; k < logs.length; ++k) {
            if (logs[k].emitter == address(t)) ++n;
        }
        assertEq(n, 0, "zero-amount entry points emit no events at all");

        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSignature("ExceedsHeld(uint256,uint256)", uint256(1), uint256(0)));
        t.release(1);

        // Positive control: `release(1)` by a minter with a held amount succeeds, so the revert above is not
        // "release always reverts"
        vm.prank(GENESIS);
        t.reserve(10e18);
        vm.prank(GENESIS);
        t.release(1);
        assertEq(t.heldOf(GENESIS), 10e18 - 1, "positive control: a normal release goes through");
    }

    // ----- Shared assertions -----

    /// The two parts of T1
    function _checkT1() internal view {
        assertLe(t.minted() + t.totalHeld(), MARKET_MINT_CAP, "T1 minted + totalHeld <= MARKET_MINT_CAP");
        assertEq(t.totalSupply(), FUND_SUPPLY + t.minted(), "T1 totalSupply == FUND_SUPPLY + minted");
        assertLe(t.totalSupply(), HARD_CAP, "T1 totalSupply <= HARD_CAP");
    }

    /// T2
    function _checkT2() internal view {
        uint256 s;
        uint256 n = t.minterCount();
        for (uint256 i = 0; i < n; ++i) {
            (address m,) = t.minterAt(i);
            s += t.heldOf(m);
        }
        assertEq(t.totalHeld(), s, "T2 totalHeld == sum heldOf");
    }

    function _mintTo(address minter, uint256 amount, address to) internal {
        address[3] memory tos = [to, address(0), address(0)];
        uint256[3] memory amts = [amount, uint256(0), 0];
        vm.prank(minter);
        t.releaseAndMint(amount, tos, amts);
    }

    function _viewOk(bytes memory data) internal view {
        (bool ok,) = address(t).staticcall(data);
        assertTrue(ok, "views must not revert");
    }

    function _hasSelector(bytes memory code, bytes4 sel) internal pure returns (bool) {
        if (code.length < 4) return false;
        for (uint256 i = 0; i + 4 <= code.length; ++i) {
            if (code[i] == sel[0] && code[i + 1] == sel[1] && code[i + 2] == sel[2] && code[i + 3] == sel[3]) {
                return true;
            }
        }
        return false;
    }

    // ===== Constants and constructor-wiring getters =====

    /// Constants and constructor-wiring getters: `name`, `symbol`, `allowance`, `HARD_CAP`, `MARKET_MINT_CAP`,
    /// `EARLY_REWARDS_CAP`, `ECOSYSTEM_FUND_SUPPLY`, `ecosystemFund`, `earlyRewards`, `genesisMinter`.
    ///
    /// Looks like noise, but falls into three groups, none of which can be skipped:
    ///   (1) The four amounts are the whitepaper's numbers (WP Ch.6, "Total Supply and Issuance"): hard cap 50B =
    ///       market minting 42.5B + Early Rewards 5B + Ecosystem Fund 2.5B. Expected values are literals.
    ///   (2) `ecosystemFund` / `earlyRewards` / `genesisMinter` are constructor wiring. Token is the only permanent
    ///       contract in the system, so miswiring can never be fixed; these three getters are the only on-chain way
    ///       to check the wiring.
    ///   (3) `allowance`: `transferFrom` reads the internal mapping directly and does not go through this view,
    ///       so the view that external integrators read needs its own coverage.
    ///
    /// Expected values come from that whitepaper section and the constructor arguments.
    function test_token_constants_and_wiring() public {
        // (1) The four whitepaper amounts (literals), also checked for consistency with each other
        assertEq(t.HARD_CAP(), 50_000_000_000e18, "hard cap 50B");
        assertEq(t.MARKET_MINT_CAP(), 42_500_000_000e18, "market settlement can mint 42.5B");
        assertEq(t.EARLY_REWARDS_CAP(), 5_000_000_000e18, "Early Rewards 5B");
        assertEq(t.ECOSYSTEM_FUND_SUPPLY(), 2_500_000_000e18, "Ecosystem Fund 2.5B");
        assertEq(
            uint256(42_500_000_000e18) + 5_000_000_000e18 + 2_500_000_000e18,
            50_000_000_000e18,
            "425 + 50 + 25 == 500 (in units of 100M; the literals are consistent)"
        );

        // (2) Constructor wiring: each address in its place; deployment mints 2.5B to the Ecosystem Fund only,
        // not a single token anywhere else
        assertEq(t.ecosystemFund(), FUND, "ecosystemFund is the constructor argument");
        assertEq(t.earlyRewards(), TREASURY, "earlyRewards is the constructor argument");
        assertEq(t.genesisMinter(), GENESIS, "genesisMinter is the constructor argument");
        assertEq(t.balanceOf(FUND), 2_500_000_000e18, "the Ecosystem Fund's 2.5B lands at ecosystemFund");
        assertEq(t.balanceOf(TREASURY), 0, "no premint to EarlyRewards");
        assertEq(t.totalSupply(), 2_500_000_000e18, "no other premine");
        assertEq(t.minted(), 0, "the premint does not count as market minting");
        assertEq(t.earlyRewardsMinted(), 0, "no Early Rewards minted yet");
        // The three addresses are pairwise distinct; otherwise the checks above might just match one address to itself
        assertTrue(t.ecosystemFund() != t.earlyRewards(), "ecosystemFund and earlyRewards must be two addresses");
        assertTrue(t.ecosystemFund() != t.genesisMinter(), "ecosystemFund and genesisMinter must differ");
        assertTrue(t.earlyRewards() != t.genesisMinter(), "earlyRewards and genesisMinter must differ");

        // (3) The three ERC20 getters
        assertEq(keccak256(bytes(t.name())), keccak256("UNRIG"), "name");
        assertEq(keccak256(bytes(t.symbol())), keccak256("UNRIG"), "symbol");
        assertEq(uint256(t.decimals()), 18, "decimals");
        assertEq(t.allowance(FUND, STRANGER), 0, "0 without approval");
        vm.prank(FUND);
        t.approve(STRANGER, 777e18);
        assertEq(t.allowance(FUND, STRANGER), 777e18, "readable after approve (transferFrom does not use this view)");
        assertEq(t.allowance(STRANGER, FUND), 0, "still 0 in the reverse direction: the two keys are not swapped");
    }

    // ===== Token constructor guards + the three releaseAndMint checks =====

    TokDeployer internal tdep = new TokDeployer();
    uint256 internal tokCtorChecks;

    function _tokCtorReverts(address o, address e, address tr, address g, bytes memory want, string memory why)
        internal
    {
        try tdep.deploy(o, e, tr, g) returns (Token) {
            revert(string.concat("should have been blocked: ", why));
        } catch (bytes memory err) {
            assertEq(keccak256(err), keccak256(want), why);
            ++tokCtorChecks;
        }
    }

    /// "Any of `owner_`, `ecosystemFund_`, `earlyRewards_`, `genesisMinter_` is 0 → `ZeroAddress()`".
    /// In each of the four cases the other three addresses are distinct nonzero values; otherwise there is no
    /// telling which position triggered the revert.
    function test_token_ctor_zero_address_guards() public {
        bytes memory zero = abi.encodeWithSignature("ZeroAddress()");
        _tokCtorReverts(address(0), M1, M2, GENESIS, zero, "owner_ is zero");
        _tokCtorReverts(M1, address(0), M2, GENESIS, zero, "ecosystemFund_ is zero");
        _tokCtorReverts(M1, M2, address(0), GENESIS, zero, "earlyRewards_ is zero");
        _tokCtorReverts(M1, M2, GENESIS, address(0), zero, "genesisMinter_ is zero");
        assertEq(tokCtorChecks, 4, "each of the four zero-address guards actually ran (counted, not assumed)");

        // Positive: all four nonzero → it deploys, and each getter equals its own argument
        // (shows that what is blocked is zero, not something else). The Ecosystem Fund premint is 2.5B
        // (WP Ch.6, "Total Supply and Issuance").
        Token k = tdep.deploy(M1, M2, GENESIS, STRANGER);
        assertEq(k.owner(), M1, "owner_");
        assertEq(k.ecosystemFund(), M2, "ecosystemFund_");
        assertEq(k.earlyRewards(), GENESIS, "earlyRewards_");
        assertEq(k.genesisMinter(), STRANGER, "genesisMinter_");
        assertEq(k.balanceOf(M2), 2_500_000_000e18, "Ecosystem Fund 2.5B");
    }

    // ===== The Early Rewards mint entry point (mintEarlyRewards) =====

    event EarlyRewardsMinted(address indexed to, uint256 amount);

    /// Only `earlyRewards()` may call it; any other address (including the owner and the genesis minter) gets
    /// `NotEarlyRewards()`
    function test_mintEarlyRewards_only_early_rewards() public {
        bytes memory no = abi.encodeWithSignature("NotEarlyRewards()");
        vm.expectRevert(no);
        t.mintEarlyRewards(SINK, 1); // owner
        vm.prank(GENESIS);
        vm.expectRevert(no);
        t.mintEarlyRewards(SINK, 1); // nor an effective minter
        vm.prank(FUND);
        vm.expectRevert(no);
        t.mintEarlyRewards(SINK, 1); // nor the Ecosystem Fund
        // Positive
        vm.expectEmit(true, false, false, true, address(t));
        emit EarlyRewardsMinted(SINK, 7e18);
        vm.prank(TREASURY);
        t.mintEarlyRewards(SINK, 7e18);
        assertEq(t.balanceOf(SINK), 7e18, "minted to the given address");
        assertEq(t.earlyRewardsMinted(), 7e18, "counted separately");
    }

    /// Capped separately at 5B; leaves the market-minting ledger alone (minted / totalHeld / available unchanged);
    /// totalSupply grows only by the amount minted
    function test_mintEarlyRewards_cap_and_separate_ledger() public {
        uint256 avail0 = t.available();
        vm.startPrank(TREASURY);
        t.mintEarlyRewards(SINK, 4_000_000_000e18);
        t.mintEarlyRewards(M1, 1_000_000_000e18); // exactly 5B
        vm.expectRevert(abi.encodeWithSignature("EarlyRewardsCapExceeded(uint256,uint256)", uint256(1), uint256(0)));
        t.mintEarlyRewards(M2, 1); // one more wei reverts
        vm.stopPrank();
        assertEq(t.earlyRewardsMinted(), 5_000_000_000e18, "exactly 5B");
        assertEq(t.minted(), 0, "market-minting counter unchanged (the early-stage check excludes Early Rewards)");
        assertEq(t.totalHeld(), 0, "reservations unchanged");
        assertEq(t.available(), avail0, "market-minting available quota unchanged");
        assertEq(
            t.totalSupply(), 2_500_000_000e18 + 5_000_000_000e18, "totalSupply = Ecosystem Fund + Early Rewards minted"
        );
    }

    /// When the cap would be exceeded, the reported remaining amount is "cap − minted so far"
    function test_mintEarlyRewards_cap_error_reports_remaining() public {
        vm.startPrank(TREASURY);
        t.mintEarlyRewards(SINK, 4_999_999_999e18);
        vm.expectRevert(
            abi.encodeWithSignature("EarlyRewardsCapExceeded(uint256,uint256)", uint256(2e18), uint256(1e18))
        );
        t.mintEarlyRewards(SINK, 2e18);
        vm.stopPrank();
    }

    /// "`for k in 0..2: amt[k] > rem → ReserveMismatch(saturating Σamt, r, s.held)`".
    ///
    /// `test_saturating_sum_reports_mismatch` covers only the overflow branch and compares only the 4-byte selector;
    /// `testFuzz_releaseAndMint_does_not_revert` uses `bound` to keep `Σamt` within `r`, so the non-overflow branch
    /// is tested here. The three values are 1000e18 / 600e18 / 600e18+1, pairwise distinct; otherwise swapped
    /// arguments could not be detected.
    function test_releaseAndMint_sum_gt_r() public {
        vm.prank(GENESIS);
        t.reserve(1_000e18);
        assertEq(t.heldOf(GENESIS), 1_000e18, "precondition: caller reserved first, else the third arg is always 0");

        address[3] memory to = [SINK, M1, M2];

        // (1) Overflow branch: the saturating sum is type(uint256).max
        uint256[3] memory big = [type(uint256).max, uint256(1), uint256(0)];
        vm.prank(GENESIS);
        vm.expectRevert(
            abi.encodeWithSignature(
                "ReserveMismatch(uint256,uint256,uint256)", type(uint256).max, uint256(600e18), uint256(1_000e18)
            )
        );
        t.releaseAndMint(600e18, to, big);

        // (2) Non-overflow branch: Σamt exceeds r by just 1 wei
        uint256[3] memory over = [uint256(300e18), uint256(200e18), uint256(100e18 + 1)];
        vm.prank(GENESIS);
        vm.expectRevert(
            abi.encodeWithSignature(
                "ReserveMismatch(uint256,uint256,uint256)", uint256(600e18 + 1), uint256(600e18), uint256(1_000e18)
            )
        );
        t.releaseAndMint(600e18, to, over);

        // (3) Boundary positive: Σamt == r passes (the control for "1 wei flips it"; required)
        uint256[3] memory exact = [uint256(300e18), uint256(200e18), uint256(100e18)];
        vm.prank(GENESIS);
        t.releaseAndMint(600e18, to, exact);
        assertEq(t.heldOf(GENESIS), 400e18, "held amount reduced by r");
        assertEq(t.minted(), 600e18, unicode"minted increased by Σamt");
        assertEq(t.totalHeld(), 400e18, "global held amount falls by the same amount");
    }

    /// "`r > s.held → ReserveMismatch(r − rem, r, s.held)`". After the loop `rem = r − Σamt`, so the first
    /// argument is `Σamt`.
    ///
    /// `bound(r, 0, held)` in `testFuzz_releaseAndMint_does_not_revert` excludes this branch, so it is called
    /// directly here.
    function test_releaseAndMint_r_gt_held() public {
        vm.prank(GENESIS);
        t.reserve(1_000e18);
        address[3] memory to = [SINK, M1, M2];
        uint256[3] memory amt = [uint256(7e18), uint256(0), uint256(0)];

        // (1) r exceeds the held amount by 1 wei; Σamt = 7e18 ≤ r, so the `amt[k] > rem` check passes first
        vm.prank(GENESIS);
        vm.expectRevert(
            abi.encodeWithSignature(
                "ReserveMismatch(uint256,uint256,uint256)", uint256(7e18), uint256(1_000e18 + 1), uint256(1_000e18)
            )
        );
        t.releaseAndMint(1_000e18 + 1, to, amt);

        // (2) Boundary positive: r exactly equal to held passes (only this catches `>` changed to `>=`)
        vm.prank(GENESIS);
        t.releaseAndMint(1_000e18, to, amt);
        assertEq(t.heldOf(GENESIS), 0, "held amount cleared");
        assertEq(t.balanceOf(SINK), 7e18, unicode"only Σamt minted");
        assertEq(t.minted(), 7e18, "minted");
        assertEq(t.totalHeld(), 0, "totalHeld");
    }

    /// "`r == 0: return  // amt must be all 0 here; no event`".
    /// "Must be all 0" is a consequence of the `amt[k] > rem` check, not a separate check.
    /// So `r == 0` with `amt ≠ 0` must be stopped at the `amt[k] > rem` check. If that check is loosened, the faulty
    /// behavior is a silent success that does nothing, which asserting only "it reverted" would not catch, so the
    /// three values are compared before and after the call.
    function test_releaseAndMint_r_zero_with_nonzero_amt() public {
        vm.prank(GENESIS);
        t.reserve(1_000e18);
        uint256 held0 = t.heldOf(GENESIS);
        uint256 minted0 = t.minted();
        uint256 sink0 = t.balanceOf(SINK);
        assertTrue(held0 > 0, "precondition: reserved first, else args 2 and 3 are equal and a swap is invisible");

        address[3] memory to = [SINK, address(0), address(0)];
        uint256[3] memory amt = [uint256(1), uint256(0), uint256(0)];
        vm.prank(GENESIS);
        vm.expectRevert(
            abi.encodeWithSignature(
                "ReserveMismatch(uint256,uint256,uint256)", uint256(1), uint256(0), uint256(1_000e18)
            )
        );
        t.releaseAndMint(0, to, amt);

        assertEq(t.heldOf(GENESIS), held0, "nothing changed");
        assertEq(t.minted(), minted0, "nothing minted on the side");
        assertEq(t.balanceOf(SINK), sink0, "recipient balance unchanged");
    }

    /// "When `amt[k] > 0 && to[k] == 0`, the ERC-20 library reverts natively with
    /// `ERC20InvalidReceiver(address(0))`".
    /// The positive control is required: `to[k] == 0` with `amt[k] == 0` must succeed as usual.
    /// What is blocked is the conjunction "amt > 0 and to == 0", not "a zero address appears in to".
    function test_releaseAndMint_zero_recipient() public {
        vm.prank(GENESIS);
        t.reserve(1_000e18);

        // (1) amt > 0 to the zero address → the library reverts
        // (Σamt = 300e18 ≤ r = 600e18 ≤ held, so the first two checks pass)
        address[3] memory bad = [SINK, address(0), SINK];
        uint256[3] memory a1 = [uint256(100e18), uint256(200e18), uint256(0)];
        vm.prank(GENESIS);
        vm.expectRevert(abi.encodeWithSignature("ERC20InvalidReceiver(address)", address(0)));
        t.releaseAndMint(600e18, bad, a1);

        // (2) Same zero address, but its amt is 0 → succeeds as usual
        uint256 sink0 = t.balanceOf(SINK);
        uint256 minted0 = t.minted();
        uint256[3] memory a2 = [uint256(100e18), uint256(0), uint256(0)];
        vm.prank(GENESIS);
        t.releaseAndMint(600e18, bad, a2);
        assertEq(t.balanceOf(SINK) - sink0, 100e18, "the zero-amount share is skipped; zero address untouched");
        assertEq(t.minted() - minted0, 100e18, "minted");
    }

    /// "Event order: `Released` first, then `Transfer` and `MarketMinted` for each share in turn."
    /// "Gate checks → all state written → transfers or mints last".
    ///
    /// `test_mint_events_reconcile` also uses `recordLogs`, but only sums and checks set membership; it never looks
    /// at index order or at `topics[2]` (the recipient).
    /// The three amounts are 100/200/300, pairwise distinct, and the three recipients are distinct; otherwise
    /// swapping indices in `to` or `amt` would keep everything green. The assertion is on exactly 7 events, not
    /// "at least some".
    function test_releaseAndMint_event_order() public {
        vm.prank(GENESIS);
        t.reserve(1_000e18);
        address A = SINK;
        address B = M1;
        address C = M2;
        assertEq(t.balanceOf(A) + t.balanceOf(B) + t.balanceOf(C), 0, "precondition: all three recipients start at 0");

        vm.recordLogs();
        vm.prank(GENESIS);
        t.releaseAndMint(600e18, [A, B, C], [uint256(100e18), uint256(200e18), uint256(300e18)]);

        Vm.Log[] memory all = vm.getRecordedLogs();
        Vm.Log[] memory logs = new Vm.Log[](all.length);
        uint256 n;
        for (uint256 k = 0; k < all.length; ++k) {
            if (all[k].emitter == address(t)) logs[n++] = all[k];
        }
        assertEq(n, 7, unicode"exactly seven: 1 Released + 3 shares × (Transfer + MarketMinted)");

        assertEq(logs[0].topics[0], keccak256("Released(address,uint256,uint256)"), "event 0 is Released");
        assertEq(address(uint160(uint256(logs[0].topics[1]))), GENESIS, "Released.minter");
        (uint256 rAmt, uint256 heldAfter) = abi.decode(logs[0].data, (uint256, uint256));
        assertEq(rAmt, 600e18, "Released.amount");
        assertEq(heldAfter, 400e18, unicode"Released.heldAfter = 1000 − 600, nonzero");

        address[3] memory who = [A, B, C];
        uint256[3] memory amt = [uint256(100e18), uint256(200e18), uint256(300e18)];
        for (uint256 k = 0; k < 3; ++k) {
            Vm.Log memory tr = logs[1 + 2 * k];
            assertEq(tr.topics[0], keccak256("Transfer(address,address,uint256)"), "Transfer");
            assertEq(address(uint160(uint256(tr.topics[1]))), address(0), "minted from the zero address");
            assertEq(address(uint160(uint256(tr.topics[2]))), who[k], "recipient matches by index");
            assertEq(abi.decode(tr.data, (uint256)), amt[k], "amount matches by index");

            Vm.Log memory em = logs[2 + 2 * k];
            assertEq(em.topics[0], keccak256("MarketMinted(address,address,uint256)"), "MarketMinted");
            assertEq(address(uint160(uint256(em.topics[1]))), GENESIS, "MarketMinted.minter");
            assertEq(address(uint160(uint256(em.topics[2]))), who[k], "MarketMinted.to");
            assertEq(abi.decode(em.data, (uint256)), amt[k], "MarketMinted.amount");
        }
    }
}
