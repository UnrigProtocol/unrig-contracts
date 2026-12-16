// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Fixture} from "../base/Fixture.sol";
import {Converter} from "../../src/Converter.sol";
import {PayoutLib} from "../../src/lib/PayoutLib.sol";
import {PayIn, Rail} from "../../src/interfaces/UnrigTypes.sol";

/// Converter stand-in that delivers less (or more) than asked.
/// The balance check in `PayoutLib.collect` is what stops a rail from underpaying, but the real Converter has its own
/// `ConversionMismatch` and can never get into an underpaid state, so reaching that check needs a rail that does
/// underpay.
///
/// It matches the real Converter wherever `collect` touches it (the `pull` signature, the three `PayIn` modes),
/// because `collect` calls it only through `IConverter`.
contract ShortConverter {
    address public immutable STABLE;
    address public immutable ETHLIKE;
    address public immutable MKT;
    /// Positive = deliver this much less on every pull; negative = deliver more (checks that the guard is `≥` only)
    int256 public delta;

    constructor(address s, address e, address m) {
        STABLE = s;
        ETHLIKE = e;
        MKT = m;
    }

    function setDelta(int256 d) external {
        delta = d;
    }

    function pull(address payer, uint256 amount, PayIn payIn) external {
        address t = payIn == PayIn.ETH ? ETHLIKE : STABLE;
        uint256 give = delta >= 0 ? amount - uint256(delta) : amount + uint256(-delta);
        (bool ok,) = t.call(abi.encodeWithSelector(0x23b872dd, payer, MKT, give));
        require(ok, "ShortConverter: pull");
    }
}

/// The status queries agree with execution; underpayment checks for `collect`.
///
/// Why this matters: `usdcInStatus` / `usdcOutStatus` are the frontend's only way to ask whether a rail will work.
/// If a status reports OK while execution reverts, the user is told they can buy in and the transaction is certain to
/// fail; if it reports an error while execution would succeed, a working rail is shut off by its own status check.
/// Neither corrupts contract state; they silently keep money out or lead users into calls that fail.
///
/// `Converter.t.sol` already checks the codes on their own. This file adds the two things it does not reach:
///   (1) All eight cases compare the full revert data, arguments included. The payout-side insufficient-allowance
///       case in `Converter.t.sol` only asserts `assertFalse(ok)`, so an implementation that hard-codes
///       `pb < g ? pb : pa` in `_revertBuy` to `pb` (reporting an absurd value ≥ g) still passes it.
///   (2) Both directions: besides the eight cases there are positive controls that status OK ⇒ execution really
///       succeeds; otherwise a `_sellRail` / `_buyRail` that always returns some error code would pass all eight.
contract ConverterRailsTest is TestBase, Fixture {
    Converter internal c;

    address internal constant STAKING = address(0x57A0);
    address internal constant PAYER = address(0xBEEF);
    address internal constant TO = address(0x7011);

    /// Conversion factor (a test-side constant, not read from the implementation)
    uint256 internal constant TO18_SPEC = 1e12;

    /// Counts the cases that ran; each test ends by asserting that every case actually ran
    uint256 internal gridChecks;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        deployFixture();
        c = new Converter(address(usdc), address(stable), address(weth), address(psm), address(this), STAKING);
        assertEq(c.TO18(), TO18_SPEC, unicode"precondition: TO18 == 10 ** (18 − 6)");

        usdc.mint(PAYER, 10_000_000e6);
        stable.mint(PAYER, 10_000_000e18);
        stable.mint(address(this), 10_000_000e18);
        vm.startPrank(PAYER);
        usdc.approve(address(c), type(uint256).max);
        stable.approve(address(c), type(uint256).max);
        vm.stopPrank();
    }

    // ============== Status ⇔ execution, eight cases ==============

    /// Pay-in side, four cases (the four checks in `_sellRail`).
    /// Each case: (1) the status code equals the expected `Rail`; (2) execution reverts and the full revert data
    /// matches the expected error byte for byte, arguments included (both numbers in `PsmSellFee(tin)` and
    /// `PsmDaiShort(amount, psmDai)` must match). Positive controls at the start and at the `psmDai == amount`
    /// endpoint check that with the rail open the status is OK and the call really succeeds.
    ///
    /// Catches: removing the first check in `_sellRail` (`amount % TO18 != 0`) fails both assertions of the first case
    /// (the status would say OK, and execution would pay the truncated `u = amount / TO18`, silently short).
    function test_sell_side_four_grids() public {
        uint256 amt = 1_000e18; // whole USDC units

        // Precondition: the rail is open to begin with and really works (not just every check happening to be false)
        assertEq(uint256(c.usdcInStatus(PAYER, amt)), uint256(uint8(Rail.OK)), "precondition: OK at start");
        _sellGoesThrough(amt);

        // (1) Not whole USDC units
        _sellGrid(amt + 1, Rail.NOT_WHOLE_UNITS, abi.encodeWithSignature("NotWholeUsdcUnits(uint256)", amt + 1));

        // (2) PSM pay-in halted (tin == HALTED)
        psm.setHaltedIn();
        _sellGrid(amt, Rail.PSM_SELL_HALTED, abi.encodeWithSignature("PsmSellHalted()"));
        psm.setTin(0);

        // (3) PSM pay-in fee: the fee value must appear unchanged as the error argument
        psm.setTin(7);
        _sellGrid(amt, Rail.PSM_SELL_FEE, abi.encodeWithSignature("PsmSellFee(uint256)", uint256(7)));
        psm.setTin(0);

        // (4) PSM DAI buffer too small: one wei short must be blocked, and both arguments must match
        uint256 psmDai = stable.balanceOf(address(psm));
        psm.drainDai(psmDai - (amt - 1));
        assertEq(stable.balanceOf(address(psm)), amt - 1, "precondition: buffer is exactly one wei short");
        _sellGrid(amt, Rail.PSM_DAI_SHORT, abi.encodeWithSignature("PsmDaiShort(uint256,uint256)", amt, amt - 1));
        // Endpoint: topped up to exactly amt, it must pass (`psmDai < amount` is strict)
        psm.fundDai(1);
        assertEq(uint256(c.usdcInStatus(PAYER, amt)), uint256(uint8(Rail.OK)), "buffer exactly enough: OK");
        _sellGoesThrough(amt);
        psm.fundDai(psmDai);

        assertEq(gridChecks, 4, "all four pay-in cases actually ran");
    }

    /// Payout side, four cases (the four checks in `_buyRail`).
    ///
    /// Cases 3 and 4 share one `Rail` code with different arguments: a short balance reports `PsmUsdcShort(g, pb)`, a
    /// short allowance reports `PsmUsdcShort(g, pa)`. That is what the `pb < g ? pb : pa` ternary is for: with `pb`
    /// hard-coded, the allowance case would report an "available" amount larger than `g`, and an operator checking
    /// the pocket balance against that number would find it is enough.
    function test_buy_side_four_grids() public {
        uint256 d = 1_000e18;
        uint256 g = d / TO18_SPEC; // g = d / TO18
        stable.mint(address(c), 1_000_000e18);

        assertEq(uint256(c.usdcOutStatus(TO, d)), uint256(uint8(Rail.OK)), "precondition: OK at start");
        _buyGoesThrough(d, g);

        // (1) PSM payout halted
        psm.setHaltedOut();
        _buyGrid(d, Rail.PSM_BUY_HALTED, abi.encodeWithSignature("PsmBuyHalted()"));
        psm.setTout(0);

        // (2) PSM payout fee
        psm.setTout(5);
        _buyGrid(d, Rail.PSM_BUY_FEE, abi.encodeWithSignature("PsmBuyFee(uint256)", uint256(5)));
        psm.setTout(0);

        // (3) Pocket balance too small (third check)
        uint256 pb0 = usdc.balanceOf(address(psm.pocket()));
        usdc.burn(address(psm.pocket()), pb0 - (g - 1));
        assertEq(
            usdc.allowance(address(psm.pocket()), address(psm)), type(uint256).max, "precondition: allowance is max"
        );
        _buyGrid(d, Rail.PSM_USDC_SHORT, abi.encodeWithSignature("PsmUsdcShort(uint256,uint256)", g, g - 1));
        usdc.mint(address(psm.pocket()), pb0 - (g - 1));

        // (4) Pocket allowance too small (fourth check): the balance is ample, only the allowance is cut to g − 2.
        //    `g − 2`, case 3's `g − 1` and the balance `pb` are pairwise distinct, so putting the wrong one in the
        //    error's "available" argument is caught.
        vm.prank(address(psm.pocket()));
        usdc.approve(address(psm), g - 2);
        uint256 pb = usdc.balanceOf(address(psm.pocket()));
        assertTrue(pb >= g, "precondition: balance is enough, so only the allowance check can block");
        assertTrue(
            pb != g - 2, "precondition: balance and allowance differ (otherwise a wrong argument would go unnoticed)"
        );
        _buyGrid(d, Rail.PSM_USDC_SHORT, abi.encodeWithSignature("PsmUsdcShort(uint256,uint256)", g, g - 2));

        // Endpoint: with the allowance raised to exactly g it passes (`pa < g` is strict)
        vm.prank(address(psm.pocket()));
        usdc.approve(address(psm), g);
        assertEq(uint256(c.usdcOutStatus(TO, d)), uint256(uint8(Rail.OK)), "allowance exactly enough: OK");
        _buyGoesThrough(d, g);

        assertEq(gridChecks, 4, "all four payout cases actually ran");
    }

    /// With `g == 0` (less than one USDC unit owed) the PSM is never touched: with the PSM fully halted and the pocket
    /// empty, such a small amount is still paid out.
    /// Catches: removing the `g == 0 → OK` check in `usdcOutStatus`, or making `payUsdc`'s `if (g > 0)`
    /// unconditional; this test then fails on the status assertion or on the execution revert.
    function test_dust_only_path_ignores_psm() public {
        stable.mint(address(c), 1e18);
        psm.setHaltedOut();
        usdc.burn(address(psm.pocket()), usdc.balanceOf(address(psm.pocket())));
        assertEq(usdc.balanceOf(address(psm.pocket())), 0, "precondition: pocket is empty");

        uint256 d = TO18_SPEC - 1; // one wei short of a USDC unit
        assertEq(uint256(c.usdcOutStatus(TO, d)), uint256(uint8(Rail.OK)), "dust: OK even with the PSM halted");
        (uint256 g, uint256 dust) = c.payUsdc(TO, d);
        assertEq(g, 0, "not even one USDC unit");
        assertEq(dust, d, "full amount paid in DAI");
        assertEq(stable.balanceOf(TO), d, "funds actually arrived");

        // Control: once the amount reaches one unit, the same PSM state gives the halted code
        assertEq(
            uint256(c.usdcOutStatus(TO, TO18_SPEC)),
            uint256(uint8(Rail.PSM_BUY_HALTED)),
            "one full unit: reports halted"
        );
    }

    // ============== Underpayment checks for `collect` ==============

    /// `collect` succeeds ⇒ the holder's balance of the asset rises by ≥ amount;
    /// a rail that delivers 1 wei less ⇒ `DepositShort(amount − 1, amount)`.
    ///
    /// Each of the three branches is exercised:
    ///   (1) stablecoin (STABLE pulled through the Converter);
    ///   (2) the `NATIVE_WRAP = true` configuration (wraps native ETH itself);
    ///   (3) the `NATIVE_WRAP = false` configuration (ETHLIKE pulled through the pass-through Converter).
    ///
    /// Catches: deleting any one of the `if (b1 < b0 + amount) revert DepositShort(...)` lines in `collect` fails the
    /// corresponding case.
    function test_collect_deposit_short_three_branches() public {
        ShortConverter sc = new ShortConverter(address(stable), address(mockEth), address(this));
        uint256 amt = 1_000e18;
        stable.mint(PAYER, amt * 10);
        mockEth.mint(PAYER, amt * 10);
        vm.startPrank(PAYER);
        stable.approve(address(sc), type(uint256).max);
        mockEth.approve(address(sc), type(uint256).max);
        vm.stopPrank();

        // -- (1) Stablecoin branch: positive control first, to confirm the path works --
        uint256 b0 = stable.balanceOf(address(this));
        _collect(address(sc), address(mockEth), false, amt, PayIn.STABLE, false, 0, bytes(""));
        assertEq(stable.balanceOf(address(this)) - b0, amt, "positive: no shortfall, balance rises by exactly amount");

        // 1 wei short: the received argument must be amount − 1
        sc.setDelta(1);
        _collect(
            address(sc),
            address(mockEth),
            false,
            amt,
            PayIn.STABLE,
            false,
            0,
            abi.encodeWithSignature("DepositShort(uint256,uint256)", amt - 1, amt)
        );

        // The guard is `≥` only: an overpayment is just a donation and must not revert.
        // Catches: changing `b1 < b0 + amount` to `b1 != b0 + amount` fails the assertion below.
        sc.setDelta(-1);
        b0 = stable.balanceOf(address(this));
        _collect(address(sc), address(mockEth), false, amt, PayIn.STABLE, false, 0, bytes(""));
        assertEq(stable.balanceOf(address(this)) - b0, amt + 1, "1 wei overpaid still goes through as a donation");
        sc.setDelta(0);

        // -- (2) NATIVE_WRAP = true: wraps native ETH itself; a short credit must be blocked too --
        vm.deal(address(this), amt * 3);
        uint256 w0 = weth.balanceOf(address(this));
        _collect(address(sc), address(weth), true, amt, PayIn.ETH, true, amt, bytes(""));
        assertEq(weth.balanceOf(address(this)) - w0, amt, "positive: wrapping gives exactly amount");

        weth.setDepositShortfall(1);
        _collect(
            address(sc),
            address(weth),
            true,
            amt,
            PayIn.ETH,
            true,
            amt,
            abi.encodeWithSignature("DepositShort(uint256,uint256)", amt - 1, amt)
        );
        weth.setDepositShortfall(0);

        // -- (3) NATIVE_WRAP = false (ETH market): pulls ETHLIKE through the pass-through rail --
        uint256 m0 = mockEth.balanceOf(address(this));
        _collect(address(sc), address(mockEth), false, amt, PayIn.ETH, true, 0, bytes(""));
        assertEq(mockEth.balanceOf(address(this)) - m0, amt, "positive: this ETH branch pulls ETHLIKE");
        assertEq(weth.balanceOf(address(this)) - w0, amt, "this branch moves not a single wei of WETH");

        sc.setDelta(1);
        _collect(
            address(sc),
            address(mockEth),
            false,
            amt,
            PayIn.ETH,
            true,
            0,
            abi.encodeWithSignature("DepositShort(uint256,uint256)", amt - 1, amt)
        );
        sc.setDelta(0);

        // -- Combinations each branch rejects --
        // Stablecoin collection with native ETH attached → UnexpectedEth; the funds are not taken
        _collect(
            address(sc),
            address(mockEth),
            false,
            amt,
            PayIn.STABLE,
            false,
            1,
            abi.encodeWithSignature("UnexpectedEth()")
        );
        // Stablecoin collection with the ETH pay-in mode → PayInNotAllowed
        _collect(
            address(sc), address(mockEth), false, amt, PayIn.ETH, false, 0, abi.encodeWithSignature("PayInNotAllowed()")
        );
        // ETH market with `NATIVE_WRAP = true` paid in USDC → PayInNotAllowed
        _collect(
            address(sc), address(weth), true, amt, PayIn.USDC, true, amt, abi.encodeWithSignature("PayInNotAllowed()")
        );
        // ETH market with `NATIVE_WRAP = true`, ETH sent does not match amount → EthAmountMismatch
        // (both numbers must match)
        _collect(
            address(sc),
            address(weth),
            true,
            amt,
            PayIn.ETH,
            true,
            amt - 1,
            abi.encodeWithSignature("EthAmountMismatch(uint256,uint256)", amt - 1, amt)
        );
        // Overpaying must be blocked too. An implementation that checks `ethIn < amount` instead of `ethIn != amount`
        // still reverts on the underpayment above; only an overpayment tells the two apart. If it got through, only
        // `amount` would be wrapped and the extra native ETH would sit in Markets unclaimed (`Markets` has no way to
        // get it back out): the user loses it.
        _collect(
            address(sc),
            address(weth),
            true,
            amt,
            PayIn.ETH,
            true,
            amt + 1,
            abi.encodeWithSignature("EthAmountMismatch(uint256,uint256)", amt + 1, amt)
        );
        // ETH market with `NATIVE_WRAP = false` sent native ETH → UnexpectedEth
        _collect(
            address(sc), address(mockEth), false, amt, PayIn.ETH, true, 1, abi.encodeWithSignature("UnexpectedEth()")
        );
    }

    // ----- Helpers -----

    /// One pay-in case: status code + full revert data from execution
    function _sellGrid(uint256 amt, Rail want, bytes memory err) internal {
        assertEq(uint256(c.usdcInStatus(PAYER, amt)), uint256(uint8(want)), "status code");
        (bool ok, bytes memory ret) =
            address(c).call(abi.encodeWithSignature("pull(address,uint256,uint8)", PAYER, amt, uint8(PayIn.USDC)));
        assertFalse(ok, "status says blocked, so execution must revert");
        assertEq(keccak256(ret), keccak256(err), "full revert data (with arguments)");
        ++gridChecks;
    }

    /// One payout case: same as above
    function _buyGrid(uint256 d, Rail want, bytes memory err) internal {
        assertEq(uint256(c.usdcOutStatus(TO, d)), uint256(uint8(want)), "status code");
        (bool ok, bytes memory ret) = address(c).call(abi.encodeWithSignature("payUsdc(address,uint256)", TO, d));
        assertFalse(ok, "status says blocked, so execution must revert");
        assertEq(keccak256(ret), keccak256(err), "full revert data (with arguments)");
        ++gridChecks;
    }

    /// Positive control: when the status is OK, execution really succeeds and the expected amount arrives.
    /// State is restored afterwards.
    function _sellGoesThrough(uint256 amt) internal {
        uint256 s = vm.snapshotState();
        uint256 m0 = stable.balanceOf(address(this));
        c.pull(PAYER, amt, PayIn.USDC);
        assertEq(stable.balanceOf(address(this)) - m0, amt, unicode"status OK ⇒ call succeeds, same amount");
        vm.revertToState(s);
    }

    function _buyGoesThrough(uint256 d, uint256 g) internal {
        uint256 s = vm.snapshotState();
        uint256 u0 = usdc.balanceOf(TO);
        c.payUsdc(TO, d);
        assertEq(usdc.balanceOf(TO) - u0, g, unicode"status OK ⇒ call succeeds and pays ⌊d / TO18⌋");
        vm.revertToState(s);
    }

    /// Runs `PayoutLib.collect` once. Empty `want` = must succeed; otherwise the full revert data is compared.
    /// It must go through a real external call (`address(this).call`): `collect` is an internal library function, and
    /// called directly its revert would surface in the test's own frame, where `vm.expectRevert` cannot catch it.
    function _collect(
        address conv,
        address ethlike,
        bool nativeWrap,
        uint256 amount,
        PayIn payIn,
        bool ethClass,
        uint256 ethIn,
        bytes memory want
    ) internal {
        (bool ok, bytes memory ret) = address(this)
            .call(
                abi.encodeWithSelector(
                    this.doCollect.selector, conv, ethlike, nativeWrap, amount, payIn, ethClass, ethIn
                )
            );
        if (want.length == 0) {
            assertTrue(ok, "this case should succeed");
        } else {
            assertFalse(ok, "this case should revert");
            assertEq(keccak256(ret), keccak256(want), "full revert data (with arguments)");
        }
    }

    /// Only the external call boundary for `_collect`; on this path this contract plays the role of Markets.
    function doCollect(
        address conv,
        address ethlike,
        bool nativeWrap,
        uint256 amount,
        PayIn payIn,
        bool ethClass,
        uint256 ethIn
    ) external {
        PayoutLib.collect(conv, address(stable), ethlike, nativeWrap, PAYER, amount, payIn, ethClass, ethIn);
    }
}
