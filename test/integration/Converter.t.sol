// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Fixture} from "../base/Fixture.sol";
import {Converter} from "../../src/Converter.sol";
import {PayIn, Rail} from "../../src/interfaces/UnrigTypes.sol";

/// Reverts on any incoming ETH
contract EthRejecter {
    receive() external payable {
        revert("no");
    }
}

/// Burns all its gas on incoming ETH (simulates a recipient that runs itself out of gas)
contract EthGasBurner {
    receive() external payable {
        while (true) {}
    }
}

/// Accepts ETH normally
contract EthTaker {
    receive() external payable {}
}

/// Reverts on every call. Etched with `vm.etch` onto a probe target's address to force `PROBE_UNAVAILABLE`.
/// (ERC20Mock's `setReverting` only affects transfers; it cannot reach read-only calls such as `paused()` /
/// `balanceOf`.)
contract BrokenProbe {
    fallback() external payable {
        revert("probe down");
    }
}

/// Converter: the only place where real money moves in and out (USDC ⇄ DAI through the PSM, WETH ⇄ native ETH).
///
/// These tests focus on the two things that are easiest to get wrong:
///   (1) The pre-check and execution must agree: whatever code `usdcInStatus` / `usdcOutStatus` reports,
///       `pull` / `payUsdc` must revert with the matching error, and when it reports OK the call must go through.
///       Otherwise the front end shows "can buy" for a transaction that is certain to fail, or blocks one that
///       would have worked.
///   (2) `payEth` must tell its two failures apart: the recipient refusing the ETH (`EthRejected`) and the
///       recipient running itself out of gas (`EthRecipientOutOfGas`). With a single error, operators cannot
///       tell whether the recipient contract is at fault or too little gas was sent.
///
/// Deployment wrapper for the constructor guards: it puts `new Converter(...)` inside an external call.
///
/// If a test calls `new` directly, a constructor revert bubbles up into the test's own frame: `vm.expectRevert`
/// cannot catch it (the cheatcode only applies to the next CALL), and foundry, seeing the test revert while an
/// expectation is armed, marks the test as passed. No later line runs and the test checks nothing.
/// `try new Converter(...)` does not catch it either: foundry's dynamic linking rewrites `new` into the
/// cheatcode call `vm.deployCode(...)`, whose revert also bypasses the normal call boundary. Only a real
/// external call catches it.
contract CvDeployer {
    function deploy(address usdc_, address dai_, address weth_, address psm_, address markets_, address staking_)
        external
        returns (Converter)
    {
        return new Converter(usdc_, dai_, weth_, psm_, markets_, staking_);
    }
}

/// Reentrancy probe: on receiving ETH it calls `payEth` again and records the result of that second call
/// instead of reverting. Not reverting is deliberate: if the lock blocks the second call, the outer call must
/// still complete, so we can verify that the lock works and blocks only the inner call.
contract Reenterer {
    address immutable C;
    bool public tried;
    bool public reentryOk;
    bytes4 public reentrySel;

    constructor(address c_) {
        C = c_;
    }

    receive() external payable {
        if (tried) return;
        tried = true;
        (bool ok, bytes memory e) =
            C.call(abi.encodeWithSignature("payEth(address,uint256)", address(this), uint256(1 ether)));
        reentryOk = ok;
        if (e.length >= 4) {
            reentrySel = bytes4(e[0]) | (bytes4(e[1]) >> 8) | (bytes4(e[2]) >> 16) | (bytes4(e[3]) >> 24);
        }
    }
}

contract ConverterTest is TestBase, Fixture {
    Converter c;

    address constant STAKING = address(0x57A0);
    address constant PAYER = address(0xBEEF);
    address constant TO = address(0x7011);

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        deployFixture();
        // This test contract acts as MARKETS so it can call the three entry points directly
        c = new Converter(address(usdc), address(stable), address(weth), address(psm), address(this), STAKING);

        usdc.mint(PAYER, 10_000_000e6);
        stable.mint(PAYER, 10_000_000e18);
        vm.startPrank(PAYER);
        usdc.approve(address(c), type(uint256).max);
        stable.approve(address(c), type(uint256).max);
        vm.stopPrank();
    }

    // ══════════════ Permissions ══════════════

    function test_permissions() public {
        vm.prank(PAYER);
        vm.expectRevert(abi.encodeWithSignature("OnlyMarkets()"));
        c.pull(PAYER, 1e18, PayIn.STABLE);

        vm.prank(PAYER);
        vm.expectRevert(abi.encodeWithSignature("OnlyHolder()"));
        c.payUsdc(TO, 1e18);

        vm.prank(PAYER);
        vm.expectRevert(abi.encodeWithSignature("OnlyHolder()"));
        c.payEth(TO, 1e18);

        // STAKING may call the two payout functions (but not pull)
        stable.mint(address(c), 1e18);
        vm.prank(STAKING);
        c.payUsdc(TO, 1e18);
        vm.prank(STAKING);
        vm.expectRevert(abi.encodeWithSignature("OnlyMarkets()"));
        c.pull(PAYER, 1e18, PayIn.STABLE);
    }

    /// `receive` accepts ETH only from WETH; ETH from anywhere else reverts, so the contract never holds ETH of
    /// unknown origin
    function test_receive_only_from_weth() public {
        vm.deal(address(this), 10 ether);
        (bool ok, bytes memory ret) = address(c).call{value: 1 ether}("");
        assertFalse(ok, "ETH sent by anyone else must revert");
        assertEq(
            bytes4(ret[0]) | (bytes4(ret[1]) >> 8) | (bytes4(ret[2]) >> 16) | (bytes4(ret[3]) >> 24),
            bytes4(keccak256("OnlyWeth()")),
            "OnlyWeth"
        );

        // Positive control: ETH unwrapped from WETH gets in (the payEth path)
        weth.deposit{value: 2 ether}();
        weth.transfer(address(c), 2 ether);
        EthTaker taker = new EthTaker();
        c.payEth(address(taker), 2 ether);
        assertEq(address(taker).balance, 2 ether, "positive control: a normal ETH payout works");
    }

    /// `PayIn.ETH` is not allowed in `pull`
    function test_pull_eth_not_allowed() public {
        vm.expectRevert(abi.encodeWithSignature("PayInNotAllowed()"));
        c.pull(PAYER, 1e18, PayIn.ETH);
    }

    // ══════════════ pull ══════════════

    /// DAI pulled directly: the funds go to MARKETS (this contract); the Converter keeps none
    function test_pull_stable_goes_straight_to_markets() public {
        uint256 m0 = stable.balanceOf(address(this));
        c.pull(PAYER, 1_234e18, PayIn.STABLE);
        assertEq(stable.balanceOf(address(this)) - m0, 1_234e18, "funds reach MARKETS");
        assertEq(stable.balanceOf(address(c)), 0, "Converter keeps no DAI");
    }

    /// USDC through the PSM: after `sellGem`, MARKETS receives the same amount of DAI and the Converter's own
    /// USDC balance is unchanged to the wei (the `ConversionMismatch` check)
    function test_pull_usdc_via_psm_leaves_no_residue() public {
        uint256 m0 = stable.balanceOf(address(this));
        uint256 c0 = usdc.balanceOf(address(c));
        c.pull(PAYER, 5_000e18, PayIn.USDC);
        assertEq(stable.balanceOf(address(this)) - m0, 5_000e18, "MARKETS receives the same amount of DAI");
        assertEq(usdc.balanceOf(address(c)), c0, "Converter's USDC unchanged to the wei");
        assertEq(stable.balanceOf(address(c)), 0, "no DAI left behind either");
    }

    /// Not a whole number of USDC units: stopped by `NotWholeUsdcUnits`, and the pre-check already says so
    function test_pull_usdc_must_be_whole_units() public {
        uint256 amt = 1e18 + 1; // has a fractional part
        assertEq(uint256(c.usdcInStatus(PAYER, amt)), uint256(uint8(Rail.NOT_WHOLE_UNITS)), "pre-check");
        vm.expectRevert(abi.encodeWithSignature("NotWholeUsdcUnits(uint256)", amt));
        c.pull(PAYER, amt, PayIn.USDC);
    }

    // ══════════════ Pre-check == execution ══════════════

    /// Pay-in side: in every state the pre-check code and the execution error must match; when the pre-check
    /// says OK, the call must actually go through.
    function test_usdcIn_status_matches_execution() public {
        uint256 amt = 1_000e18;

        // OK: goes through
        assertEq(uint256(c.usdcInStatus(PAYER, amt)), uint256(uint8(Rail.OK)), "OK");
        uint256 snap = vm.snapshotState();
        c.pull(PAYER, amt, PayIn.USDC);
        vm.revertToState(snap);

        // PSM pay-in halted
        psm.setHaltedIn();
        _inPair(amt, Rail.PSM_SELL_HALTED, abi.encodeWithSignature("PsmSellHalted()"));
        psm.setTin(0);

        // PSM charges a pay-in fee
        psm.setTin(1);
        _inPair(amt, Rail.PSM_SELL_FEE, abi.encodeWithSignature("PsmSellFee(uint256)", uint256(1)));
        psm.setTin(0);

        // PSM does not hold enough DAI
        uint256 psmDai = stable.balanceOf(address(psm));
        psm.drainDai(psmDai - (amt - 1));
        _inPair(amt, Rail.PSM_DAI_SHORT, abi.encodeWithSignature("PsmDaiShort(uint256,uint256)", amt, amt - 1));
        psm.fundDai(psmDai);

        // USDC paused / a party frozen: only the pre-check sees these (execution relies on USDC itself reverting)
        usdc.setPaused(true);
        assertEq(uint256(c.usdcInStatus(PAYER, amt)), uint256(uint8(Rail.USDC_PAUSED)), "USDC_PAUSED");
        usdc.setPaused(false);

        usdc.setFrozen(PAYER, true);
        assertEq(uint256(c.usdcInStatus(PAYER, amt)), uint256(uint8(Rail.PAYER_FROZEN)), "PAYER_FROZEN");
        usdc.setFrozen(PAYER, false);

        usdc.setFrozen(address(c), true);
        assertEq(uint256(c.usdcInStatus(PAYER, amt)), uint256(uint8(Rail.CONVERTER_FROZEN)), "CONVERTER_FROZEN");
        usdc.setFrozen(address(c), false);

        usdc.setFrozen(address(psm), true);
        assertEq(uint256(c.usdcInStatus(PAYER, amt)), uint256(uint8(Rail.PSM_FROZEN)), "PSM_FROZEN");
        usdc.setFrozen(address(psm), false);

        // Allowance short / balance short
        vm.prank(PAYER);
        usdc.approve(address(c), 0);
        assertEq(uint256(c.usdcInStatus(PAYER, amt)), uint256(uint8(Rail.ALLOWANCE_SHORT)), "ALLOWANCE_SHORT");
        vm.prank(PAYER);
        usdc.approve(address(c), type(uint256).max);

        // Balance short: use an address with an allowance but no balance, otherwise ALLOWANCE_SHORT is hit first
        address poor = address(0xB0000);
        vm.prank(poor);
        usdc.approve(address(c), type(uint256).max);
        assertEq(uint256(c.usdcInStatus(poor, amt)), uint256(uint8(Rail.BALANCE_SHORT)), "BALANCE_SHORT");

        // Final positive control: with everything restored it is OK again
        assertEq(uint256(c.usdcInStatus(PAYER, amt)), uint256(uint8(Rail.OK)), "OK again after restoring");
    }

    /// Same on the pay-out side
    function test_usdcOut_status_matches_execution() public {
        uint256 d = 1_000e18;
        stable.mint(address(c), 10_000e18);

        assertEq(uint256(c.usdcOutStatus(TO, d)), uint256(uint8(Rail.OK)), "OK");
        uint256 snap = vm.snapshotState();
        c.payUsdc(TO, d);
        vm.revertToState(snap);

        psm.setHaltedOut();
        _outPair(d, Rail.PSM_BUY_HALTED, abi.encodeWithSignature("PsmBuyHalted()"));
        psm.setTout(0);

        psm.setTout(3);
        _outPair(d, Rail.PSM_BUY_FEE, abi.encodeWithSignature("PsmBuyFee(uint256)", uint256(3)));
        psm.setTout(0);

        // The pocket does not hold enough USDC
        uint256 pb = usdc.balanceOf(address(psm.pocket()));
        uint256 g = d / TO18;
        usdc.burn(address(psm.pocket()), pb - (g - 1));
        assertEq(uint256(c.usdcOutStatus(TO, d)), uint256(uint8(Rail.PSM_USDC_SHORT)), "PSM_USDC_SHORT");
        (bool ok, bytes memory why) = address(c).call(abi.encodeWithSignature("payUsdc(address,uint256)", TO, d));
        assertFalse(ok, "execution must be blocked too");
        // Checking only that it reverts is not enough: a revert for any other reason would also pass.
        // Compare the arguments too: the pre-check reports `PSM_USDC_SHORT`, so execution must revert with
        // `PsmUsdcShort(needed, available)`, and both numbers must match.
        assertEq(
            keccak256(why),
            keccak256(abi.encodeWithSignature("PsmUsdcShort(uint256,uint256)", g, g - 1)),
            "reverts with PsmUsdcShort, with both arguments (needed / available) correct"
        );

        // Positive control: top the pocket up to exactly enough and the same payment goes through
        usdc.mint(address(psm.pocket()), 1);
        assertEq(uint256(c.usdcOutStatus(TO, d)), uint256(uint8(Rail.OK)), "one more smallest unit makes it OK");
        c.payUsdc(TO, d);
        usdc.burn(address(psm.pocket()), usdc.balanceOf(address(psm.pocket())));
        usdc.mint(address(psm.pocket()), pb);
        usdc.mint(address(psm.pocket()), pb);

        usdc.setFrozen(TO, true);
        assertEq(uint256(c.usdcOutStatus(TO, d)), uint256(uint8(Rail.RECIPIENT_FROZEN)), "RECIPIENT_FROZEN");
        usdc.setFrozen(TO, false);

        assertEq(uint256(c.usdcOutStatus(TO, d)), uint256(uint8(Rail.OK)), "OK again after restoring");
    }

    /// The probe itself fails → `PROBE_UNAVAILABLE`, rather than treating "unreadable" as "open"
    function test_status_probe_unavailable() public {
        bytes memory orig = address(psm).code;
        BrokenProbe bp = new BrokenProbe();
        vm.etch(address(psm), address(bp).code); // the PSM's tin() / tout() now revert

        assertEq(uint256(c.usdcInStatus(PAYER, 1e18)), uint256(uint8(Rail.PROBE_UNAVAILABLE)), "in");
        assertEq(uint256(c.usdcOutStatus(TO, 1e18)), uint256(uint8(Rail.PROBE_UNAVAILABLE)), "out");

        vm.etch(address(psm), orig);
        assertEq(uint256(c.usdcInStatus(PAYER, 1e18)), uint256(uint8(Rail.OK)), "positive control: OK once restored");
        assertEq(uint256(c.usdcOutStatus(TO, 1e18)), uint256(uint8(Rail.OK)), "positive control: OK once restored");
    }

    /// The three views never revert (any arguments, any external state)
    function testFuzz_views_never_revert(uint256 amount, address who) public {
        BrokenProbe bp = new BrokenProbe();
        vm.etch(address(psm), address(bp).code); // must not revert even with the probe target broken
        _viewOk(abi.encodeWithSignature("quoteUsdcOut(uint256)", amount));
        _viewOk(abi.encodeWithSignature("usdcInStatus(address,uint256)", who, amount));
        _viewOk(abi.encodeWithSignature("usdcOutStatus(address,uint256)", who, amount));
    }

    // ══════════════ payUsdc: whole units + dust ══════════════

    /// The `(usdcOut, dust)` reported by `quoteUsdcOut` must match what actually happens, to the wei,
    /// and the Converter's DAI drops by exactly `d` (the `ConversionMismatch` check)
    function testFuzz_payUsdc_quote_equals_execution(uint256 d) public {
        d = bound(d, 0, 5_000e18);
        stable.mint(address(c), 10_000e18);
        (uint256 qg, uint256 qd) = c.quoteUsdcOut(d);
        assertEq(qg * TO18 + qd, d, "the two parts add up to exactly d");

        uint256 dai0 = stable.balanceOf(address(c));
        uint256 u0 = usdc.balanceOf(TO);
        uint256 t0 = stable.balanceOf(TO);
        (uint256 g, uint256 dust) = c.payUsdc(TO, d);

        assertEq(g, qg, "quoted USDC amount == actual");
        assertEq(dust, qd, "quoted dust == actual");
        assertEq(usdc.balanceOf(TO) - u0, g, "USDC received by the recipient");
        assertEq(stable.balanceOf(TO) - t0, dust, "dust paid in DAI");
        assertEq(dai0 - stable.balanceOf(address(c)), d, "Converter's DAI drops by exactly d");
    }

    /// Dust only (less than one USDC unit): the PSM is skipped and the whole amount is paid in DAI
    function test_payUsdc_dust_only() public {
        stable.mint(address(c), 1e18);
        uint256 t0 = stable.balanceOf(TO);
        (uint256 g, uint256 dust) = c.payUsdc(TO, TO18 - 1);
        assertEq(g, 0, "less than one USDC unit");
        assertEq(dust, TO18 - 1, "all dust");
        assertEq(stable.balanceOf(TO) - t0, TO18 - 1, "paid in DAI");
        assertEq(usdc.balanceOf(TO), 0, "no USDC moved");
    }

    /// Not enough DAI held: `NotHeld(needed, held)`
    function test_payUsdc_not_held() public {
        stable.mint(address(c), 5e18);
        vm.expectRevert(abi.encodeWithSignature("NotHeld(uint256,uint256)", uint256(6e18), uint256(5e18)));
        c.payUsdc(TO, 6e18);
    }

    // ══════════════ payEth ══════════════

    function _fundWeth(uint256 amount) internal {
        vm.deal(address(this), amount);
        weth.deposit{value: amount}();
        weth.transfer(address(c), amount);
    }

    /// Normal ETH payout: WETH goes down, the recipient's native ETH goes up, the Converter keeps no ETH
    function test_payEth_happy_path() public {
        _fundWeth(3 ether);
        EthTaker taker = new EthTaker();
        c.payEth(address(taker), 3 ether);
        assertEq(address(taker).balance, 3 ether, "recipient receives native ETH");
        assertEq(weth.balanceOf(address(c)), 0, "weth");
        assertEq(address(c).balance, 0, "Converter keeps no ETH");
    }

    /// The two disallowed recipient addresses
    function test_payEth_invalid_recipients() public {
        _fundWeth(1 ether);
        vm.expectRevert(abi.encodeWithSignature("InvalidEthRecipient(address)", address(weth)));
        c.payEth(address(weth), 1 ether);
        vm.expectRevert(abi.encodeWithSignature("InvalidEthRecipient(address)", address(c)));
        c.payEth(address(c), 1 ether);
    }

    /// Not enough WETH held
    function test_payEth_not_held() public {
        _fundWeth(1 ether);
        vm.expectRevert(abi.encodeWithSignature("NotHeld(uint256,uint256)", uint256(2 ether), uint256(1 ether)));
        c.payEth(TO, 2 ether);
    }

    /// The two failures must be distinguishable: refusing the ETH → `EthRejected`; running itself out of gas →
    /// `EthRecipientOutOfGas`. The point of this test is that the two errors differ: a single error would also
    /// block the payment, but operators could not tell whose problem it is.
    function test_payEth_rejected_vs_out_of_gas_are_distinct() public {
        _fundWeth(4 ether);
        EthRejecter rej = new EthRejecter();
        EthGasBurner burner = new EthGasBurner();

        (bool ok, bytes memory ret) =
            address(c).call(abi.encodeWithSignature("payEth(address,uint256)", address(rej), uint256(1 ether)));
        assertFalse(ok, "a refusal must revert");
        assertEq(_sel(ret), bytes4(keccak256("EthRejected(address)")), unicode"refusal → EthRejected");

        (ok, ret) = address(c).call{gas: 3_000_000}(
            abi.encodeWithSignature("payEth(address,uint256)", address(burner), uint256(1 ether))
        );
        assertFalse(ok, "running out of gas also reverts");
        assertEq(
            _sel(ret),
            bytes4(keccak256("EthRecipientOutOfGas(address)")),
            unicode"out of gas → EthRecipientOutOfGas (a different error from the one above)"
        );
        assertTrue(
            bytes4(keccak256("EthRejected(address)")) != bytes4(keccak256("EthRecipientOutOfGas(address)")),
            "(the two errors are distinct by definition)"
        );

        // Nothing changed after the failures: WETH is still there and no ETH leaked out
        assertEq(weth.balanceOf(address(c)), 4 ether, "whole call reverted, WETH unchanged");
        assertEq(address(c).balance, 0, "eth");
    }

    /// `POCKET_FROZEN`: when Circle freezes the pocket, the whole USDC rail is closed. Both the pay-in and
    /// pay-out sides must report this code, not the generic `PROBE_UNAVAILABLE` or `PSM_FROZEN` (which would send
    /// the caller to the wrong remedy).
    function test_pocket_frozen_is_reported_on_both_sides() public {
        uint256 amt = 1_000e18; // pay-in amount is in wad and must be whole USDC units
        uint256 d = 1_000e18;
        stable.mint(address(c), 10_000e18);

        assertEq(uint256(c.usdcInStatus(PAYER, amt)), uint256(uint8(Rail.OK)), "precondition: open to begin with");
        assertEq(uint256(c.usdcOutStatus(TO, d)), uint256(uint8(Rail.OK)), "precondition: pay-out also open");

        usdc.setFrozen(address(psm.pocket()), true);
        assertEq(uint256(c.usdcInStatus(PAYER, amt)), uint256(uint8(Rail.POCKET_FROZEN)), "in POCKET_FROZEN");
        assertEq(uint256(c.usdcOutStatus(TO, d)), uint256(uint8(Rail.POCKET_FROZEN)), "out POCKET_FROZEN");

        // Distinct from `PSM_FROZEN`: the pocket is frozen, not the PSM, so the code must differ
        assertTrue(uint8(Rail.POCKET_FROZEN) != uint8(Rail.PSM_FROZEN), "the two codes differ");

        usdc.setFrozen(address(psm.pocket()), false);
        assertEq(uint256(c.usdcInStatus(PAYER, amt)), uint256(uint8(Rail.OK)), "open again after unfreezing");
    }

    /// The second `PSM_USDC_SHORT` check in `_buyRail`: the pocket has enough balance but not enough allowance for
    /// the PSM. In practice the pocket changed implementation or its allowance was reset: the money is there, but
    /// the PSM cannot take it.
    function test_buyRail_catches_short_pocket_allowance() public {
        uint256 d = 1_000e18;
        uint256 g = d / TO18;
        stable.mint(address(c), 10_000e18);

        // The balance is sufficient; confirm that first, otherwise we cannot tell which check blocked it below
        assertTrue(usdc.balanceOf(address(psm.pocket())) >= g, "precondition: the pocket's balance is sufficient");
        assertEq(uint256(c.usdcOutStatus(TO, d)), uint256(uint8(Rail.OK)), "precondition: open to begin with");

        // Lower only the allowance, to one smallest unit short
        vm.prank(address(psm.pocket()));
        usdc.approve(address(psm), g - 1);

        assertEq(
            uint256(c.usdcOutStatus(TO, d)),
            uint256(uint8(Rail.PSM_USDC_SHORT)),
            "an allowance shortfall is also PSM_USDC_SHORT"
        );
        (bool ok,) = address(c).call(abi.encodeWithSignature("payUsdc(address,uint256)", TO, d));
        assertFalse(ok, "execution must be blocked too");

        // Boundary: an allowance of exactly g goes through
        vm.prank(address(psm.pocket()));
        usdc.approve(address(psm), g);
        assertEq(uint256(c.usdcOutStatus(TO, d)), uint256(uint8(Rail.OK)), "exactly enough goes through");
        c.payUsdc(TO, d);
        assertEq(usdc.balanceOf(TO), g, "the funds actually arrived");
    }

    /// Reentrancy lock on the three locked entry points: `pull` / `payUsdc` / `payEth` all carry `nonReentrant`.
    ///
    /// The recipient here calls `payEth` again from `receive`, re-entering as soon as the ETH arrives. The lock
    /// must block the second call (rather than let it pay out the contract's remaining ETH again).
    function test_reentrancy_lock_on_payEth() public {
        // The probe must be the address allowed to call, otherwise the second call is stopped by `OnlyHolder`
        // first and never reaches the lock (the test would then check permissions, not the lock).
        Reenterer impl = new Reenterer(address(c));
        vm.etch(STAKING, address(impl).code);
        Reenterer r = Reenterer(payable(STAKING));

        weth.deposit{value: 5 ether}();
        weth.transfer(address(c), 5 ether);

        c.payEth(STAKING, 1 ether); // the outer call completes normally

        assertTrue(r.tried(), "precondition: it did call back once (otherwise this test checks nothing)");
        assertFalse(r.reentryOk(), "the second call was blocked");
        assertEq(r.reentrySel(), bytes4(keccak256("Reentrant()")), "blocked by the reentrancy lock, not another guard");
        assertEq(STAKING.balance, 1 ether, "the outer payment arrived; only one amount went out");
        assertEq(weth.balanceOf(address(c)), 4 ether, "WETH down by exactly one amount");
    }

    // ══════════════ Constructor checks ══════════════

    uint256 internal ctorChecks;
    CvDeployer internal dep = new CvDeployer();

    /// Deploys a Converter that must be rejected and compares the full revert data (including arguments).
    /// Why this goes through `CvDeployer` instead of a direct `new`: see the comment on `CvDeployer`.
    function _ctorReverts(
        address usdc_,
        address dai_,
        address weth_,
        address psm_,
        address markets_,
        address staking_,
        bytes memory want,
        string memory why
    ) internal {
        try dep.deploy(usdc_, dai_, weth_, psm_, markets_, staking_) returns (Converter) {
            revert(string.concat("should have been rejected: ", why));
        } catch (bytes memory err) {
            assertEq(keccak256(err), keccak256(want), why);
            ++ctorChecks;
        }
    }

    function test_constructor_guards() public {
        address U = address(usdc);
        address D = address(stable);
        address W = address(weth);
        address P = address(psm);
        address M = address(this);
        bytes memory zero = abi.encodeWithSignature("ZeroAddress()");
        bytes memory mism = abi.encodeWithSignature("PsmMismatch()");

        // Try each of the six address slots one at a time
        _ctorReverts(address(0), D, W, P, M, STAKING, zero, "usdc_ is zero");
        _ctorReverts(U, address(0), W, P, M, STAKING, zero, "dai_ is zero");
        _ctorReverts(U, D, address(0), P, M, STAKING, zero, "weth_ is zero");
        _ctorReverts(U, D, W, address(0), M, STAKING, zero, "psm_ is zero");
        _ctorReverts(U, D, W, P, address(0), STAKING, zero, "markets_ is zero");
        _ctorReverts(U, D, W, P, M, address(0), zero, "staking_ is zero");

        // PSM gem / dai mismatch (the two tokens swapped)
        _ctorReverts(D, U, W, P, M, STAKING, mism, "PSM gem/dai mismatch");

        // Unsupported USDC decimals: one check at each end, 0 and 19
        usdc.setDecimals(0);
        _ctorReverts(
            U, D, W, P, M, STAKING, abi.encodeWithSignature("DecimalsUnsupported(uint8)", uint8(0)), "USDC decimals = 0"
        );
        usdc.setDecimals(19);
        _ctorReverts(
            U,
            D,
            W,
            P,
            M,
            STAKING,
            abi.encodeWithSignature("DecimalsUnsupported(uint8)", uint8(19)),
            "USDC decimals = 19"
        );

        // The second PsmMismatch: the decimals are valid, but the conversion factor disagrees with the PSM's.
        // USDC set to 8 decimals → `to18 = 1e10`, while PsmMock's `to18ConversionFactor` was fixed at 1e12 when
        // the pool was created.
        usdc.setDecimals(8);
        _ctorReverts(U, D, W, P, M, STAKING, mism, "conversion factor disagrees with the PSM");
        usdc.setDecimals(6);

        // Positive control: this test must actually run to the end.
        assertEq(ctorChecks, 10, "all ten constructor checks actually ran");

        // The one that deploys: the values derived in the constructor are correct
        Converter ok = dep.deploy(U, D, W, P, M, STAKING);
        assertEq(ok.POCKET(), psm.pocket(), "pocket is read from the PSM at deploy");
        assertEq(ok.TO18(), 1e12, unicode"6-decimal USDC → conversion factor 1e12");
    }

    // ───── Helpers ─────

    /// Pay-in side: the pre-check code and the execution error must match
    function _inPair(uint256 amt, Rail want, bytes memory err) internal {
        assertEq(uint256(c.usdcInStatus(PAYER, amt)), uint256(uint8(want)), "pre-check code");
        vm.expectRevert(err);
        c.pull(PAYER, amt, PayIn.USDC);
    }

    function _outPair(uint256 d, Rail want, bytes memory err) internal {
        assertEq(uint256(c.usdcOutStatus(TO, d)), uint256(uint8(want)), "pre-check code");
        vm.expectRevert(err);
        c.payUsdc(TO, d);
    }

    function _viewOk(bytes memory data) internal view {
        (bool ok,) = address(c).staticcall(data);
        assertTrue(ok, "views must not revert");
    }

    function _sel(bytes memory ret) internal pure returns (bytes4 s) {
        if (ret.length < 4) return bytes4(0);
        assembly { s := mload(add(ret, 0x20)) }
    }
}
