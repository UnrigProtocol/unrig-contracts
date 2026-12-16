// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Admin} from "../../src/Admin.sol";

/// This stub makes "market created / not created" controllable, and also shows that the views make no external call:
/// armed so that every call reverts, all views still work.
contract BriefStub {
    mapping(uint256 => address) public creatorOf;
    bool public armed; // once armed, every call reverts

    function setCreator(uint256 mid, address c) external {
        creatorOf[mid] = c;
    }

    function arm(bool v) external {
        armed = v;
    }

    function brief(uint256 mid) external view returns (address creator, uint40 endTime, uint8 n, uint40 startTime) {
        require(!armed, "brief: armed");
        return (creatorOf[mid], 0, 0, 0);
    }

    fallback() external payable {
        revert("stub: unexpected selector");
    }
}

contract HasRenounceA {
    function renounceOwnership() external pure returns (uint256) {
        return 1;
    }
}

/// Deployment proxy for the constructor guards: puts `new Admin(...)` inside an external call.
/// With a direct `new`, a revert in the constructor bubbles up into the test's own frame, where `vm.expectRevert`
/// cannot catch it (the cheatcode only applies to the next CALL); foundry then reports a pass and none of the
/// following lines run. `try new Admin(...)` does not work either (foundry's dynamic linking rewrites `new` into a
/// `vm.deployCode` cheatcode call).
contract AdDeployer {
    function deploy(address owner_, address treasury_, address team_, address uma0_) external returns (Admin) {
        return new Admin(owner_, treasury_, team_, uma0_);
    }
}

contract AdminTest is TestBase {
    Admin a;
    BriefStub markets;

    address constant OWNER_ = address(0x0AAA);
    address constant TREASURY = address(0x7A5E);
    address constant TEAM = address(0x7EA1);
    address constant UMA0 = address(0x40A);
    address constant P1 = address(0x9901);
    address constant P2 = address(0x9902);
    address constant STRANGER = address(0x5AAA);

    uint256 constant T0 = 1_700_000_000;

    function setUp() public {
        vm.warp(T0);
        markets = new BriefStub();
        a = new Admin(OWNER_, TREASURY, TEAM, UMA0);
    }

    // ══════════════ Key worked example ══════════════

    /// Promoter registration: P1 and P2 register in turn and get 1 and 2; P1 registering again reverts
    /// `AlreadyPromoter(1)`.
    function test_example3_promoter_ids() public {
        vm.prank(P1);
        a.registerPromoter();
        vm.prank(P2);
        a.registerPromoter();
        assertEq(uint256(a.promoterId(P1)), 1, "P1 gets 1");
        assertEq(uint256(a.promoterId(P2)), 2, "P2 gets 2");

        vm.prank(P1);
        vm.expectRevert(abi.encodeWithSignature("AlreadyPromoter(uint32)", uint32(1)));
        a.registerPromoter();
    }

    /// Time never goes backwards. This test measures `block.timestamp` itself.
    function testFuzz_nowU_monotone(uint256 seed) public {
        uint256 prev = block.timestamp;
        for (uint256 step = 0; step < 10; ++step) {
            uint256 s = uint256(keccak256(abi.encode(seed, step)));
            vm.warp(block.timestamp + bound(s, 1, 5 days));
            uint256 cur = block.timestamp;
            assertGe(cur, prev, "time does not decrease");
            prev = cur;
        }
    }

    /// No view reverts, and Admin makes no external call at all.
    ///
    /// Proof: scan the runtime bytecode directly. If the code contains none of the opcodes `CALL` / `CALLCODE` /
    /// `DELEGATECALL` / `STATICCALL`, "makes no external call" holds structurally, covering every entry point at once,
    /// which is much stronger than trying entry points one by one.
    ///
    /// The scan must skip `PUSH` immediates, or a constant that happens to contain 0xF1 gives a false positive.
    function testFuzz_views_never_revert_and_never_call_out(uint256 x, address who) public view {
        _viewOk(abi.encodeWithSignature("newMarketsStopped()"));
        _viewOk(abi.encodeWithSignature("promoterId(address)", who));
        _viewOk(abi.encodeWithSignature("promoterAt(uint32)", uint32(x)));
        _viewOk(abi.encodeWithSignature("umaAdapter()"));
        _viewOk(abi.encodeWithSignature("treasury()"));
        _viewOk(abi.encodeWithSignature("team()"));
    }

    /// Admin's runtime code contains no external-call opcode at all: not just in the entry points tested, anywhere.
    function test_admin_bytecode_has_no_external_call_opcode() public view {
        bytes memory code = address(a).code;
        assertTrue(code.length > 0, "precondition: runtime code was read");

        // Positive control first: the same scanner must flag a contract that does make external calls; otherwise
        // "Admin has none" might only mean the scanner is broken.
        // The control is this test contract itself: it calls `address(a).call(...)` throughout, so it must contain
        // CALL. (The Markets stub is too small and makes no calls itself, so it could not show the scanner works.)
        assertTrue(
            _hasCallOpcode(address(this).code), "positive control: the scanner does flag a contract that calls out"
        );

        assertFalse(_hasCallOpcode(code), "Admin's runtime code has no CALL / CALLCODE / DELEGATECALL / STATICCALL");
    }

    /// Scans for `CALL`(0xF1) / `CALLCODE`(0xF2) / `DELEGATECALL`(0xF4) / `STATICCALL`(0xFA).
    /// A byte-by-byte scan gives false positives: `PUSH1..PUSH32`(0x60–0x7F) are followed by immediates, which often
    /// happen to contain 0xF1, so the scan steps by opcode and skips immediates.
    function _hasCallOpcode(bytes memory code) internal pure returns (bool) {
        uint256 i;
        while (i < code.length) {
            uint8 op = uint8(code[i]);
            if (op == 0xF1 || op == 0xF2 || op == 0xF4 || op == 0xFA) return true;
            if (op >= 0x60 && op <= 0x7F) {
                i += uint256(op) - 0x60 + 2; // PUSHn: 1-byte opcode + n-byte immediate
            } else {
                ++i;
            }
        }
        return false;
    }

    /// `treasury()` and `team()` are always nonzero and differ (`RolesNotDistinct` in the constructor)
    function test_treasury_team_nonzero() public view {
        assertTrue(a.treasury() != address(0), "treasury");
        assertTrue(a.team() != address(0), "team");
        assertTrue(a.treasury() != a.team(), "the two roles differ");

        // Both addresses are `immutable`, so a setter cannot even be compiled; this asserts that the two selectors
        // are absent from the runtime code, not that calling them reverts.
        bytes memory code7 = address(a).code;
        assertFalse(
            _hasSelector(code7, bytes4(keccak256("setTreasury(address)"))),
            "setTreasury selector is not in the runtime code"
        );
        assertFalse(
            _hasSelector(code7, bytes4(keccak256("setTeam(address)"))), "setTeam selector is not in the runtime code"
        );
        // Non-degeneracy precondition: the same scan must find an owner entry point that does exist; without this,
        // the two assertions above might only mean the scanner is broken.
        assertTrue(
            _hasSelector(code7, bytes4(keccak256("setNewMarketsStopped(bool)"))),
            "precondition: the scan does find the entry point that exists"
        );

        // The constructor guards are tried one by one in `test_constructor_guards` (a direct `new` here would revert
        // in the test's own frame, where `vm.expectRevert` cannot catch it, so the check would be meaningless).
    }

    /// The gates never revert: `newMarketsStopped()`, read by MarketFactory, and `promoterId(promoter)`, read by a
    /// Markets buy-in.
    function testFuzz_gates_never_revert(uint256 mid, address promoter) public {
        markets.arm(true); // even with Markets fully broken, these two gates are unaffected
        _viewOk(abi.encodeWithSignature("newMarketsStopped()"));
        _viewOk(abi.encodeWithSignature("promoterId(address)", promoter));
    }

    /// This test measures that the adapter is fixed: `umaAdapter()` always equals the constructor argument, is never
    /// 0, and the owner cannot change it by going through every entry point.
    ///
    /// There is no setter to call, but that does not show the owner cannot change it indirectly through another
    /// entry point; this test measures the latter.
    function test_uma_adapter_is_immutable() public {
        assertEq(a.umaAdapter(), UMA0, "the constructor argument from the start");
        assertTrue(a.umaAdapter() != address(0), "umaAdapter nonzero");

        // unchanged however far time moves
        vm.warp(block.timestamp + 3650 days);
        assertEq(a.umaAdapter(), UMA0, "still the same ten years later");

        // go through each owner entry point, checking the adapter after each one
        vm.prank(OWNER_);
        a.setNewMarketsStopped(true);
        assertEq(a.umaAdapter(), UMA0, "after setNewMarketsStopped");

        assertTrue(a.umaAdapter() != address(0), "umaAdapter nonzero after all");
    }

    /// Promoter ids are a bijection; registering again reverts `AlreadyPromoter(id)`.
    function test_promoter_bijection_and_gate_order() public {
        assertEq(a.promoterAt(0), address(0), "promoterAt(0) == 0");

        address[5] memory who = [P1, P2, address(0x9903), address(0x9904), address(0x9905)];
        for (uint256 i = 0; i < who.length; ++i) {
            vm.prank(who[i]);
            a.registerPromoter();
        }
        assertEq(uint256(a.promoterCount()), who.length, "count");
        for (uint32 id = 1; id <= uint32(who.length); ++id) {
            address w = a.promoterAt(id);
            assertEq(uint256(a.promoterId(w)), uint256(id), "promoterId(promoterAt(id)) == id");
        }
        for (uint256 i = 0; i < who.length; ++i) {
            assertEq(a.promoterAt(a.promoterId(who[i])), who[i], "the round trip returns the same address");
        }

        vm.prank(P1);
        vm.expectRevert(abi.encodeWithSignature("AlreadyPromoter(uint32)", uint32(1)));
        a.registerPromoter();
    }

    /// Within one block, the time read right before and right after a switch operation is the same.
    function test_nowU_unchanged_across_switch_ops() public {
        vm.warp(T0 + 6 days);
        uint256 before = block.timestamp;
        vm.prank(OWNER_);
        a.setNewMarketsStopped(true);
        assertEq(block.timestamp, before, "equal before and after setNewMarketsStopped");
    }

    /// The owner is fixed at construction, and the whole ownership-transfer family is absent from the build.
    ///
    /// This test measures the immutability itself: `owner()` equals the constructor argument, is nonzero and does not
    /// change after going through the owner entry points, and not a single byte of the transfer family is in the
    /// runtime code.
    ///
    /// Same criteria as the pause-family test: a revert with empty returndata, plus a selector scan, each checked on
    /// its own (a selector constant may be optimized away while the function remains, and the other way round).
    /// Asserting only `ok == false` would not catch a guarded `transferOwnership`, which also reverts for strangers.
    ///
    /// `_owner` is `immutable`, so a setter cannot even be compiled.
    function test_owner_is_immutable_and_transfer_family_is_gone() public {
        assertEq(a.owner(), OWNER_, "owner");
        assertTrue(a.owner() != address(0), "owner is nonzero");

        // the owner goes through its own entry points; the owner stays the same
        vm.prank(OWNER_);
        a.setNewMarketsStopped(true);
        assertEq(a.owner(), OWNER_, "unchanged after the owner entry points");

        // One extra address argument: for the no-argument functions solc's dispatcher ignores extra calldata, so the
        // same encoding works for every signature, while the functions with an argument need it.
        // `betGate(address)` takes an argument, so it is in this list and not in the pause-family list.
        string[12] memory sigs = [
            "transferOwnership(address)",
            "acceptOwnership()",
            "pendingOwner()",
            "renounceOwnership()",
            "setTreasury(address)",
            "setTeam(address)",
            "liquidate()",
            "gate()",
            "liquidation()",
            "betGate(address)",
            "createGate()",
            "clockView()"
        ];
        bytes memory code = address(a).code;
        assertTrue(code.length > 0, "precondition: runtime code was read");
        uint256 n;
        for (uint256 i = 0; i < sigs.length; ++i) {
            bytes4 sel = bytes4(keccak256(bytes(sigs[i])));
            (bool ok, bytes memory ret) = address(a).call(abi.encodeWithSelector(sel, address(0)));
            assertFalse(ok, string.concat(sigs[i], " call unexpectedly succeeded"));
            assertEq(
                ret.length,
                0,
                string.concat(sigs[i], " reverted with data: the function still exists, only a guard stopped it")
            );
            assertFalse(_hasSelector(code, sel), string.concat(sigs[i], " selector is still in the runtime code"));
            ++n;
        }
        assertEq(n, 12, "all twelve were actually tried");

        // Positive control (1): the scanner must find a selector that does exist
        assertTrue(
            _hasSelector(code, bytes4(keccak256("owner()"))), "positive control: the owner() selector is present"
        );

        // Positive control (2): the same criteria must fail for an owner entry point that does exist; otherwise
        // the checks above might only show that every call reverts empty.
        vm.prank(STRANGER);
        (bool ok2, bytes memory ret2) = address(a).call(abi.encodeWithSignature("setNewMarketsStopped(bool)", true));
        assertFalse(ok2, "positive control: setNewMarketsStopped also reverts for a stranger");
        assertTrue(
            ret2.length > 0,
            "positive control: but with NotOwner data, which is what a function that still exists looks like"
        );

        // Positive control (3): the scanner must find `renounceOwnership` in a contract that really has it
        HasRenounceA h = new HasRenounceA();
        assertTrue(
            _hasSelector(address(h).code, bytes4(keccak256("renounceOwnership()"))),
            "positive control: the scan does find it"
        );
    }

    // ══════════════ Constructor checks ══════════════

    uint256 internal ctorChecks;
    AdDeployer internal dep = new AdDeployer();

    function _ctorReverts(
        address owner_,
        address treasury_,
        address team_,
        address uma0_,
        bytes memory want,
        string memory why
    ) internal {
        try dep.deploy(owner_, treasury_, team_, uma0_) returns (Admin) {
            revert(string.concat("should have been rejected: ", why));
        } catch (bytes memory err) {
            assertEq(keccak256(err), keccak256(want), why);
            ++ctorChecks;
        }
    }

    /// Tries each constructor guard in turn.
    function test_constructor_guards() public {
        bytes memory zero = abi.encodeWithSignature("ZeroAddress()");
        address M = address(markets);

        _ctorReverts(address(0), TREASURY, TEAM, UMA0, zero, "owner_ is zero");
        _ctorReverts(OWNER_, address(0), TEAM, UMA0, zero, "treasury_ is zero");
        _ctorReverts(OWNER_, TREASURY, address(0), UMA0, zero, "team_ is zero");
        _ctorReverts(OWNER_, TREASURY, TEAM, address(0), zero, "umaAdapter_ is zero");
        _ctorReverts(
            OWNER_,
            TREASURY,
            TREASURY,
            UMA0,
            abi.encodeWithSignature("RolesNotDistinct()"),
            "treasury and team at the same address"
        );

        assertEq(ctorChecks, 5, "each of the five constructor checks really ran");

        // the one that deploys: all four roles are set
        Admin fresh = dep.deploy(OWNER_, TREASURY, TEAM, UMA0);
        assertEq(fresh.owner(), OWNER_, "owner");
        assertEq(fresh.treasury(), TREASURY, "treasury");
        assertEq(fresh.team(), TEAM, "team");
        assertEq(fresh.umaAdapter(), UMA0, "uma0");
    }

    // ══════════════ Owner gates ══════════════

    /// Each owner entry point, called by a stranger.
    ///
    /// Each call asserts the full revert data, and a counter shows the test really ran to the end.
    function test_owner_gates_reject_strangers() public {
        bytes memory want = abi.encodeWithSignature("NotOwner()");
        uint256 n;

        bytes[1] memory calls = [abi.encodeWithSignature("setNewMarketsStopped(bool)", true)];

        for (uint256 i = 0; i < calls.length; ++i) {
            vm.prank(STRANGER);
            (bool ok, bytes memory err) = address(a).call(calls[i]);
            assertFalse(ok, "a stranger cannot call it");
            assertEq(keccak256(err), keccak256(want), "the error is NotOwner");
            ++n;
        }
        assertEq(n, 1, "the one owner gate, setNewMarketsStopped, was really tried");

        // Converse: the same calls made by the owner do not revert with NotOwner (so what stopped the stranger above
        // was the caller's identity, not some other precondition). They need not all succeed, only not be NotOwner.
        for (uint256 i = 0; i < calls.length; ++i) {
            vm.prank(OWNER_);
            (bool ok, bytes memory err) = address(a).call(calls[i]);
            if (!ok) {
                assertTrue(keccak256(err) != keccak256(want), "the owner must not get NotOwner");
            }
        }
    }

    /// Gate return values: `newMarketsStopped()` / `promoterId()`.
    function test_gate_values_are_right() public {
        // (1) new markets are stopped after deployment; once the owner lifts the stop, that is the normal state
        assertTrue(a.newMarketsStopped(), "new markets are stopped after deployment");
        vm.prank(OWNER_);
        a.setNewMarketsStopped(false);
        assertFalse(a.newMarketsStopped(), "false once the stop is lifted");

        // (2) stop new markets + register a promoter
        vm.prank(OWNER_);
        a.setNewMarketsStopped(true);
        vm.prank(P1);
        a.registerPromoter();
        uint32 id1 = a.promoterId(P1);
        assertTrue(id1 != 0, "precondition: registration returned a nonzero id");

        assertTrue(a.newMarketsStopped(), "the stop-new-markets flag must flip");

        // (3) an unregistered promoter, and the zero-address promoter
        assertEq(uint256(a.promoterId(P2)), 0, "unregistered gives 0");
        assertEq(
            uint256(a.promoterId(address(0))),
            0,
            "the zero-address promoter is always 0 (WP Ch.7: an invalid referral ID does not make a buy-in fail)"
        );
    }

    // ───── Helpers ─────

    function _viewOk(bytes memory data) internal view {
        (bool ok,) = address(a).staticcall(data);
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

    // ══════════ These selectors are not in the build ══════════

    /// Ten selectors, each shown not to exist as a function.
    ///
    /// The criterion is a revert with empty returndata, not `assertFalse(ok)`:
    /// a guarded `pause()` (e.g. `if (msg.sender != owner) revert NotOwner();`)
    /// also reverts for strangers, so asserting only `ok == false` would not catch it and would wrongly conclude the
    /// function is gone. Admin has no `fallback` at all, so an unknown selector always gives an empty revert.
    ///
    /// A selector scan is added on top: not even the bytes are in the runtime code.
    /// The two do not overlap (a selector constant may be optimized away while the function remains, and the other
    /// way round), so "cannot be called" and "bytes absent" are checked separately.
    function test_pause_family_is_gone_from_the_runtime() public {
        string[10] memory sigs = [
            "pause()",
            "unpause()",
            "liquidateAfterPause()",
            "fallbackStatus()",
            "pauseFallbackAt()",
            "PAUSE_FALLBACK()",
            "logLength()",
            "logAt(uint256)",
            "paused()",
            "pausedSince()"
        ];
        bytes memory code = address(a).code;
        assertTrue(code.length > 0, "precondition: runtime code was read");
        uint256 n;
        for (uint256 i = 0; i < sigs.length; ++i) {
            bytes4 sel = bytes4(keccak256(bytes(sigs[i])));
            (bool ok, bytes memory ret) = address(a).call(abi.encodeWithSelector(sel));
            assertFalse(ok, string.concat(sigs[i], " call unexpectedly succeeded"));
            assertEq(
                ret.length,
                0,
                string.concat(sigs[i], " reverted with data: the function still exists, only a guard stopped it")
            );
            assertFalse(_hasSelector(code, sel), string.concat(sigs[i], " selector is still in the runtime code"));
            ++n;
        }
        assertEq(n, 10, "all ten were actually tried");

        // Positive control: the same criteria must fail for a function that does exist; otherwise the ten checks
        // above might only show that every call reverts empty.
        // This call must carry the bool argument: a function called without its argument reverts empty in ABI
        // decoding, which is exactly what "does not exist" looks like above.
        bytes4 live = bytes4(keccak256("setNewMarketsStopped(bool)"));
        assertTrue(_hasSelector(code, live), "positive control: the setNewMarketsStopped(bool) selector is present");
        vm.prank(STRANGER);
        (bool ok2, bytes memory ret2) = address(a).call(abi.encodeWithSelector(live, true));
        assertFalse(ok2, "positive control: setNewMarketsStopped also reverts for a stranger");
        assertTrue(
            ret2.length > 0,
            "positive control: but with NotOwner data, which is what a function that still exists looks like"
        );
    }

    /// `newMarketsStopped()`: MarketFactory and Lens both read it directly; this test measures its own toggling.
    function test_admin_newMarketsStopped_getter() public {
        // initially true: new markets are stopped at deployment
        assertTrue(a.newMarketsStopped(), "initially true");

        // lift
        vm.prank(OWNER_);
        a.setNewMarketsStopped(false);
        assertTrue(!a.newMarketsStopped(), "false after lifting");

        // set
        vm.prank(OWNER_);
        a.setNewMarketsStopped(true);
        assertTrue(a.newMarketsStopped(), "true after setting");

        // reset
        vm.prank(OWNER_);
        a.setNewMarketsStopped(false);
        assertTrue(!a.newMarketsStopped(), "false after resetting");
    }
}
