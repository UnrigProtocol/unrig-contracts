// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Fixture} from "../base/Fixture.sol";
import {Converter} from "../../src/Converter.sol";
import {PayoutLib} from "../../src/lib/PayoutLib.sol";
import {PayIn, PayOut} from "../../src/interfaces/UnrigTypes.sol";

/// The amount identity of `payUsdc`, and the Converter's four balances returning to their starting values.
///
/// This file covers two things `Converter.t.sol` cannot reach:
///
/// (1) Expected amounts must not come from the implementation. `testFuzz_payUsdc_quote_equals_execution` in
///     `Converter.t.sol` compares "what `quoteUsdcOut` reports == what actually happens". Both sides are the
///     implementation: if `_split` is wrong as a whole (say `g = d / 1e6`), both are wrong together and that
///     test still passes. Here every expected value is computed in the test: `g = d / TO18`,
///     `dust = d − g·TO18`, with `TO18` written as the test-side constant `TO18_SPEC` from "mainnet USDC has
///     6 decimals → 10 ** (18 − 6)". The tests do not call `c.TO18()` (that is the number reported by the
///     implementation under test).
///
/// (2) The two converting legs of `PayoutLib.pay` first `send` the funds to the Converter, then ask it to
///     convert. An implementation without those two transfers would have the Converter pay out of funds
///     donated to it: the recipient still gets paid, and `payUsdc`'s own `ConversionMismatch` check still
///     passes (it compares against `d0 − d`, and `d0` already includes the donation). Only "the Converter's
///     four balances after the call == before" catches it, so in this file the Converter always starts with
///     donations.
///
/// This test contract is itself the Converter's `MARKETS` (the token-holding side), so the tests run the real
/// `PayoutLib.pay`.
interface IBalOf {
    function balanceOf(address) external view returns (uint256);
}

/// Probe: records three observed values at the moment native ETH arrives.
/// `receive` must not revert: a revert makes the whole payment fail with `EthRejected`, and the order cannot
/// be observed at all. `Converter.payEth` uses `call(gas(), to, w, ...)` (forwarding all gas), so the SSTOREs
/// here are safe; this is not the 2,300 gas stipend.
contract OrderProbe {
    bool public hit;
    uint256 public usdcAtCallback;
    uint256 public stableAtCallback;
    uint256 public convEthAtCallback;

    address internal immutable U;
    address internal immutable S;
    address internal immutable C;

    constructor(address u, address st, address cv) {
        U = u;
        S = st;
        C = cv;
    }

    receive() external payable {
        hit = true;
        usdcAtCallback = IBalOf(U).balanceOf(address(this));
        stableAtCallback = IBalOf(S).balanceOf(address(this));
        convEthAtCallback = C.balance;
    }
}

contract ConverterAmountsTest is TestBase, Fixture {
    Converter internal c;

    address internal constant STAKING = address(0x57A0);
    address internal constant PAYER = address(0xBEEF);
    address internal constant TO = address(0x7011);
    address internal constant OTHER = address(0x0111);

    /// `TO18 = 10 ** (18 − USDC.decimals())`; mainnet USDC has 6 decimals ⇒ 1e12.
    /// This value is not copied from `c.TO18()`.
    uint256 internal constant TO18_SPEC = 1e12;

    /// The Converter's four balances
    struct Bal4 {
        uint256 dai;
        uint256 usdc;
        uint256 weth;
        uint256 eth;
    }

    /// How many times `_identityOnce` actually ran in this test, so an emptied table cannot pass vacuously
    uint256 internal identityRuns;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        deployFixture();
        // This test contract acts as MARKETS: it is the recipient of `pull` and the caller of `payUsdc` / `payEth`
        c = new Converter(address(usdc), address(stable), address(weth), address(psm), address(this), STAKING);

        // Precondition: the conversion factor computed by the constructor is TO18_SPEC.
        // Every expected value below uses TO18_SPEC; this checks the test-side number against the on-chain one once.
        assertEq(c.TO18(), TO18_SPEC, unicode"precondition: TO18 == 10 ** (18 − 6)");

        stable.mint(address(this), 100_000_000e18);
        usdc.mint(PAYER, 10_000_000e6);
        stable.mint(PAYER, 10_000_000e18);
        stable.mint(OTHER, 1_000e18);
        usdc.mint(OTHER, 1_000e6);
        vm.startPrank(PAYER);
        usdc.approve(address(c), type(uint256).max);
        stable.approve(address(c), type(uint256).max);
        vm.stopPrank();
    }

    // ══════════════ Amount identity ══════════════

    /// A successful `payUsdc(to, d)` ⇒ `ΔUSDC(to) == ⌊d / TO18⌋`
    /// and `ΔUSDC(to)·TO18 + ΔSTABLE(to) == d`, and the return values equal these two deltas.
    ///
    /// The table covers every boundary of `_split`: 0, 1, one unit minus one, exactly one unit, one unit plus one,
    /// a whole multiple, a whole multiple plus dust, and an arbitrary value. Every expected value is computed in
    /// the test.
    ///
    /// An implementation without the dust transfer in `Converter.payUsdc`
    /// (`if (dust > 0) PayoutLib.send(_DAI, to, dust);`) fails the rows with dust.
    function test_amount_identity_table() public {
        uint256[9] memory ds = [
            uint256(0),
            1,
            TO18_SPEC - 1,
            TO18_SPEC,
            TO18_SPEC + 1,
            3 * TO18_SPEC,
            1_000e18,
            1_000e18 + 7,
            12_345_678_901_234_567_890
        ];
        for (uint256 k = 0; k < ds.length; ++k) {
            _identityOnce(ds[k]);
        }
        assertEq(identityRuns, ds.length, "every row of the table actually ran");
        // Non-degenerate endpoints: the table has both a dust-only row and a zero-dust row, so both branches run
        assertTrue(TO18_SPEC - 1 < TO18_SPEC, "precondition: the table has a row with g == 0");
        assertTrue(3 * TO18_SPEC % TO18_SPEC == 0, "precondition: the table has a row with dust == 0");
    }

    /// Random version of the same identity: it holds for any `d`; expected values are again computed in the test.
    function testFuzz_amount_identity(uint256 d) public {
        _identityOnce(bound(d, 0, 50_000e18));
        assertEq(identityRuns, 1, "ran once");
    }

    /// One identity check: pays `d` to `TO` and compares each item against expected values computed in the test.
    function _identityOnce(uint256 d) internal {
        // g = d / TO18; dust = d − g·TO18
        uint256 g = d / TO18_SPEC;
        uint256 dust = d - g * TO18_SPEC;
        assertTrue(dust < TO18_SPEC, "dust < TO18");

        uint256 u0 = usdc.balanceOf(TO);
        uint256 s0 = stable.balanceOf(TO);

        // Preview and execution use the same `_split`: check the preview first
        (uint256 qg, uint256 qd) = c.quoteUsdcOut(d);
        assertEq(qg, g, unicode"quoteUsdcOut usdcOut == ⌊d / TO18⌋");
        assertEq(qd, dust, unicode"quoteUsdcOut dust == d − g·TO18");

        // Execution: the holding contract (this contract) first transfers d to the Converter, then asks it to convert
        if (d != 0) require(stable.transfer(address(c), d), "fund");
        (uint256 rg, uint256 rd) = c.payUsdc(TO, d);

        assertEq(rg, g, unicode"returned usdcOut == ⌊d / TO18⌋");
        assertEq(rd, dust, unicode"returned dust == d − g·TO18");
        assertEq(usdc.balanceOf(TO) - u0, g, unicode"ΔUSDC(to) == ⌊d / TO18⌋");
        assertEq(stable.balanceOf(TO) - s0, dust, unicode"ΔSTABLE(to) == dust");
        // The identity itself: the two parts add up to exactly d, to the wei; nothing is lost on the way
        assertEq(
            (usdc.balanceOf(TO) - u0) * TO18_SPEC + (stable.balanceOf(TO) - s0),
            d,
            "USDC part x TO18 + STABLE part == d"
        );
        ++identityRuns;
    }

    // ══════════════ Four balances return ══════════════

    /// After a payout in which both legs convert, each of the Converter's four balances (DAI, USDC, WETH,
    /// native ETH) is back to its value before the call.
    ///
    /// This is the core test of the file, and the only one that catches a `PayoutLib.pay` without the two
    /// `send(..., conv, ...)` transfers. The Converter starts with donations, so an implementation that skips
    /// "send to the Converter first" still pays successfully, the recipient still gets paid, and `payUsdc`'s own
    /// `ConversionMismatch` check still passes: the donated funds are spent instead.
    /// Only these four balance assertions catch it.
    ///
    /// It also covers this case: one external transaction enters two locked entry points in turn, `payUsdc` and
    /// then `payEth`; `payUsdc` ends with `return`, the modifier still clears the lock, and the second entry
    /// succeeds.
    function test_four_balances_return_after_pay() public {
        uint256 amt0 = 1_000e18 + 7; // with dust, so the dust leg is exercised too
        uint256 amt1 = 3 ether;

        _seedAndDonate();
        Bal4 memory b0 = _snap4(address(c));

        // Precondition: the donations must exceed what this payout needs, otherwise an implementation without the
        // stablecoin leg's `send` would just revert with `NotHeld`, and this test would be checking the balance
        // threshold rather than the balances returning.
        assertTrue(b0.dai > amt0, "precondition: the Converter's donations cover this DAI leg");
        assertTrue(b0.weth > amt1, "precondition: the donations cover this WETH leg");
        assertTrue(b0.usdc > 0, "precondition: Converter also holds donated USDC (else the USDC check is 0 == 0)");
        assertTrue(b0.eth > 0, "precondition: it also holds force-sent native ETH");

        // The holding contract's (this contract's) own funds
        uint256 mkt0dai = stable.balanceOf(address(this));
        vm.deal(address(this), amt1);
        weth.deposit{value: amt1}();

        (uint256 g, uint256 dust) = PayoutLib.pay(
            address(c), address(stable), address(weth), TO, amt0, amt1, PayOut({convertStable: true, convertEth: true})
        );

        // Non-degeneracy precondition: this payout really has dust, otherwise an implementation without the dust
        // transfer would pass either way
        assertTrue(dust > 0, "precondition: this payout has dust");
        assertEq(g, amt0 / TO18_SPEC, "USDC part matches g = amt0 / TO18");
        assertEq(dust, amt0 - g * TO18_SPEC, "dust matches amt0 - g * TO18");

        // ── The balances return ──
        Bal4 memory b1 = _snap4(address(c));
        assertEq(b1.dai, b0.dai, "Converter's DAI back to its value before the call");
        assertEq(b1.usdc, b0.usdc, "USDC back to its value before the call (WP Ch.9: never retains USDC)");
        assertEq(b1.weth, b0.weth, "WETH back to its value before the call");
        assertEq(b1.eth, b0.eth, "native ETH back to its value before the call");

        // Positive control: the money really was paid out (otherwise the four checks above also hold when nothing
        // moves)
        assertEq(usdc.balanceOf(TO), g, "USDC received by the recipient");
        assertEq(stable.balanceOf(TO), dust, "dust DAI received by the recipient");
        assertEq(TO.balance, amt1, "recipient's native ETH up by exactly amt1");
        // The holding contract's balance drops by exactly what it sent; no money appears from nowhere
        assertEq(mkt0dai - stable.balanceOf(address(this)), amt0, "holding contract's DAI down by exactly amt0");
        assertEq(weth.balanceOf(address(this)), 0, "holding contract's WETH all sent out");
    }

    /// Pay-in side: after `pull`, the Converter's four balances are likewise unchanged to the wei.
    /// The USDC balance matters most: with `sellGem`, USDC goes into the Converter and then into the pocket, and
    /// any wei left behind in between is exactly what `ConversionMismatch` must catch.
    function test_four_balances_return_after_pull() public {
        _seedAndDonate();
        Bal4 memory b0 = _snap4(address(c));
        assertTrue(b0.usdc > 0, "precondition: the Converter holds donated USDC");

        c.pull(PAYER, 2_500e18, PayIn.USDC);
        Bal4 memory b1 = _snap4(address(c));
        assertEq(b1.dai, b0.dai, "USDC pay-in: DAI unchanged");
        assertEq(b1.usdc, b0.usdc, "USDC pay-in: not a single wei of USDC left behind");
        assertEq(b1.weth, b0.weth, "weth");
        assertEq(b1.eth, b0.eth, "eth");

        c.pull(PAYER, 777e18, PayIn.STABLE);
        Bal4 memory b2 = _snap4(address(c));
        assertEq(b2.dai, b0.dai, "DAI pulled directly: does not pass through the Converter");
        assertEq(b2.usdc, b0.usdc, "usdc");
        assertEq(b2.weth, b0.weth, "weth");
        assertEq(b2.eth, b0.eth, "eth");
    }

    /// Across any call, the USDC balance of the holding contract (MARKETS here) is unchanged.
    /// The account charged by `pull` is `payer`; no other user's balance changes.
    ///
    /// Both need non-degeneracy pinned first: MARKETS and the bystander must already hold USDC,
    /// otherwise "unchanged" just means `0 == 0`.
    function test_balance_invariants_hold_on_pull() public {
        usdc.mint(address(this), 4_321e6); // donation held by MARKETS
        uint256 mktUsdc0 = usdc.balanceOf(address(this));
        uint256 mktDai0 = stable.balanceOf(address(this));
        uint256 payerUsdc0 = usdc.balanceOf(PAYER);
        uint256 payerDai0 = stable.balanceOf(PAYER);
        uint256 otherUsdc0 = usdc.balanceOf(OTHER);
        uint256 otherDai0 = stable.balanceOf(OTHER);
        assertTrue(mktUsdc0 > 0, "precondition: MARKETS already holds USDC");
        assertTrue(otherUsdc0 > 0, "precondition: the bystander already holds USDC");

        uint256 amt = 2_500e18;
        c.pull(PAYER, amt, PayIn.USDC);

        // Only payer is charged, by exactly amount / TO18 USDC units
        assertEq(payerUsdc0 - usdc.balanceOf(PAYER), amt / TO18_SPEC, "payer is charged, exactly amt / TO18");
        assertEq(stable.balanceOf(PAYER), payerDai0, "payer's DAI untouched");
        assertEq(usdc.balanceOf(OTHER), otherUsdc0, "bystander's USDC untouched");
        assertEq(stable.balanceOf(OTHER), otherDai0, "bystander's DAI untouched");
        // MARKETS receives DAI; its USDC is unchanged to the wei
        assertEq(stable.balanceOf(address(this)) - mktDai0, amt, "MARKETS receives the same amount of DAI");
        assertEq(usdc.balanceOf(address(this)), mktUsdc0, "USDC of MARKETS unchanged");

        // Same for the DAI route: only payer's DAI moves
        payerDai0 = stable.balanceOf(PAYER);
        mktDai0 = stable.balanceOf(address(this));
        c.pull(PAYER, 300e18, PayIn.STABLE);
        assertEq(payerDai0 - stable.balanceOf(PAYER), 300e18, "DAI route also charges only payer");
        assertEq(usdc.balanceOf(PAYER), payerUsdc0 - amt / TO18_SPEC, "DAI route does not touch payer's USDC");
        assertEq(stable.balanceOf(address(this)) - mktDai0, 300e18, "markets dai");
        assertEq(usdc.balanceOf(address(this)), mktUsdc0, "USDC of MARKETS still unchanged");
    }

    /// Pay-out side: in `payUsdc` the PSM transfers the USDC from the pocket straight to the recipient, so
    /// neither the holding contract (MARKETS) in between nor the Converter should touch a single wei of it.
    function test_balance_invariant_holds_on_payUsdc() public {
        usdc.mint(address(this), 4_321e6);
        _seedAndDonate();
        uint256 mktUsdc0 = usdc.balanceOf(address(this));
        uint256 cvUsdc0 = usdc.balanceOf(address(c));
        assertTrue(mktUsdc0 > 0 && cvUsdc0 > 0, "precondition: both already hold USDC");

        PayoutLib.pay(
            address(c),
            address(stable),
            address(weth),
            TO,
            2_000e18 + 3,
            0,
            PayOut({convertStable: true, convertEth: false})
        );

        assertEq(usdc.balanceOf(address(this)), mktUsdc0, "USDC of MARKETS unchanged");
        assertEq(usdc.balanceOf(address(c)), cvUsdc0, "Converter's USDC unchanged");
        assertEq(usdc.balanceOf(TO), (2_000e18 + 3) / TO18_SPEC, "USDC goes straight to the recipient");
    }

    // ══════════════ Seeds and donations ══════════════

    /// (1) Without seeds (the Converter starts with zero DAI / WETH), the whole path still works;
    /// (2) after a 1 wei donation of each token, the amount identity is unchanged to the wei.
    ///
    /// This guards against an implementation that quietly uses its own balance as the ledger: if anything is
    /// computed from balances, a 1 wei donation shifts the identity by one.
    function test_donations_and_seeds() public {
        // (1) No seeds, no donations: the Converter starts with all four balances at 0
        Bal4 memory z = _snap4(address(c));
        assertEq(z.dai, 0, "precondition: no seed DAI at the start");
        assertEq(z.weth, 0, "precondition: no seed WETH at the start");
        _identityOnce(4_000e18 + 11);

        // (2) Donate 1 wei of each token (a seed looks the same)
        stable.mint(address(c), 1);
        usdc.mint(address(c), 1);
        vm.deal(address(this), 1);
        weth.deposit{value: 1}();
        require(weth.transfer(address(c), 1), "seed weth");
        vm.deal(address(c), 1); // 1 wei of force-sent native ETH
        Bal4 memory s = _snap4(address(c));
        assertEq(s.dai, 1, "seed dai");
        assertEq(s.usdc, 1, "seed usdc");
        assertEq(s.weth, 1, "seed weth");
        assertEq(s.eth, 1, "seed eth");

        // The identity is unchanged
        _identityOnce(4_000e18 + 11);
        _identityOnce(TO18_SPEC - 1);

        // The donations stay put: all four balances are still 1 wei
        Bal4 memory s2 = _snap4(address(c));
        assertEq(s2.dai, 1, "the donated 1 wei of DAI is untouched");
        assertEq(s2.usdc, 1, "the donated 1 wei of USDC is untouched");
        assertEq(s2.weth, 1, "the donated 1 wei of WETH is untouched");
        assertEq(s2.eth, 1, "the force-sent 1 wei of native ETH is untouched");
        assertEq(identityRuns, 3, "all three identity checks actually ran");
    }

    // ═════════════ The ETH leg is the last external call ═════════════

    /// The ETH leg always comes after the stablecoin leg. When it goes through the Converter it sends native ETH,
    /// the only point in the whole call that runs untrusted code, so it must be the last external call: in the
    /// trace of `pay`, nothing makes an external call in the same transaction after `payEth`'s value transfer.
    ///
    /// The other tests that call `PayoutLib.pay` only assert final balances; an implementation that swaps the
    /// two `if` blocks in `PayoutLib.pay` passes all four balance assertions. The order is only visible at the
    /// moment of the callback, so here the recipient checks its own balances in `receive`: when the ETH
    /// arrives, the stablecoin leg must already have fully landed.
    function test_eth_leg_is_the_last_external_call() public {
        uint256 amt0 = 1_000e18 + 7; // with dust: USDC and dust are two independent observed values
        uint256 amt1 = 3 ether;

        _seedAndDonate();
        OrderProbe probe = new OrderProbe(address(usdc), address(stable), address(c));
        uint256 convEth0 = address(c).balance;

        // The holding contract's (this contract's) own funds
        vm.deal(address(this), amt1);
        weth.deposit{value: amt1}();

        assertTrue(amt0 % TO18_SPEC != 0, "precondition: stablecoin leg has dust, so USDC and dust are two numbers");
        assertTrue(amt1 > 0, "precondition: both legs non-zero, otherwise only one leg runs and there is no order");
        assertEq(usdc.balanceOf(address(probe)), 0, "precondition: the recipient starts with 0 USDC");
        assertEq(stable.balanceOf(address(probe)), 0, "precondition: and with 0 of the dust token");

        (uint256 g, uint256 dust) = PayoutLib.pay(
            address(c),
            address(stable),
            address(weth),
            address(probe),
            amt0,
            amt1,
            PayOut({convertStable: true, convertEth: true})
        );

        assertTrue(probe.hit(), "precondition: the value transfer reached the recipient's code (else vacuous)");
        assertTrue(g > 0 && dust > 0, "precondition: both observed values non-zero (else the checks are 0 == 0)");

        // ── When the ETH arrives, the stablecoin leg has fully landed ──
        assertEq(probe.usdcAtCallback(), g, "USDC already in at the callback: ETH leg comes after the stablecoin leg");
        assertEq(probe.stableAtCallback(), dust, "dust also already received at the callback");
        assertEq(
            probe.convEthAtCallback(), convEth0, "the Converter keeps no native ETH (only what was force-sent earlier)"
        );
        assertEq(address(probe).balance, amt1, "the recipient receives the whole ETH leg");
    }

    /// A 1 wei leg must still be paid.
    ///
    /// Each leg of `pay` is gated by `!= 0`. An implementation that relaxes `if (amt0 != 0)` to `if (amt0 > 1)`
    /// silently skips a 1 wei payment: the amount owed is never paid and stays in the contract with nobody able
    /// to claim it, and the caller cannot see the difference in the return values (the direct-payment branch
    /// returns nothing). This is not dust: dust is what is left after amounts are credited to each person,
    /// while this 1 wei has already been credited to someone.
    ///
    /// The other tests that call `PayoutLib.pay` only assert final balances, with amounts on the order of
    /// `1_000e18 + 7` and `3 ether`. A 1 wei difference would show in those balances, but none of them uses
    /// an amount of 1.
    ///
    /// One case per leg, then both legs at once.
    function test_a_one_wei_leg_must_still_be_paid() public {
        stable.mint(address(this), 4);
        vm.deal(address(this), 4);
        weth.deposit{value: 4}();

        uint256 s0 = stable.balanceOf(TO);
        uint256 w0 = weth.balanceOf(TO);
        assertEq(s0, 0, "precondition: the recipient starts with 0 stablecoin");
        assertEq(w0, 0, "precondition: and with 0 WETH");

        // ── Stablecoin leg of 1 wei (direct payment, not through the Converter) ──
        PayoutLib.pay(
            address(c), address(stable), address(weth), TO, 1, 0, PayOut({convertStable: false, convertEth: false})
        );
        assertEq(stable.balanceOf(TO), 1, "pin: a 1 wei stablecoin leg must actually be paid");

        // ── ETH leg of 1 wei (the symmetric case) ──
        PayoutLib.pay(
            address(c), address(stable), address(weth), TO, 0, 1, PayOut({convertStable: false, convertEth: false})
        );
        assertEq(weth.balanceOf(TO), 1, "pin: a 1 wei ETH leg must be paid too (the symmetric case)");

        // ── Both legs at 1 wei ──
        PayoutLib.pay(
            address(c), address(stable), address(weth), TO, 1, 1, PayOut({convertStable: false, convertEth: false})
        );
        assertEq(stable.balanceOf(TO), 2, "both legs at 1 wei: stablecoin adds up to 2");
        assertEq(weth.balanceOf(TO), 2, "both legs at 1 wei: WETH adds up to 2");

        // Negative control: with both legs at 0 nothing should happen (shows that the cases above are not
        // "every call transfers")
        PayoutLib.pay(
            address(c), address(stable), address(weth), TO, 0, 0, PayOut({convertStable: false, convertEth: false})
        );
        assertEq(stable.balanceOf(TO), 2, "negative control: stablecoin unchanged with both legs at 0");
        assertEq(weth.balanceOf(TO), 2, "negative control: WETH unchanged with both legs at 0");
    }

    // ───── Helpers ─────

    /// Seeds (1 wei DAI + 1 wei WETH) plus a sizeable donation.
    /// The donation makes it observable if the Converter spends funds that do not belong to this payment.
    function _seedAndDonate() internal {
        stable.mint(address(c), 10_000e18 + 1);
        usdc.mint(address(c), 777e6);
        vm.deal(address(this), 5 ether + 1);
        weth.deposit{value: 5 ether + 1}();
        require(weth.transfer(address(c), 5 ether + 1), "donate weth");
        vm.deal(address(c), 3 ether); // force-sent native ETH (the kind `receive` cannot block)
    }

    function _snap4(address a) internal view returns (Bal4 memory b) {
        b.dai = stable.balanceOf(a);
        b.usdc = usdc.balanceOf(a);
        b.weth = weth.balanceOf(a);
        b.eth = a.balance;
    }
}
