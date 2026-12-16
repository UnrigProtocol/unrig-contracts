// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Fixture} from "../base/Fixture.sol";
import {Converter} from "../../src/Converter.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {PayIn, Rail} from "../../src/interfaces/UnrigTypes.sol";
import {
    ConversionMismatch,
    TokenTransferFailed,
    PsmMismatch,
    EthRejected,
    EthRecipientOutOfGas
} from "../../src/interfaces/UnrigErrors.sol";

/// The Converter's defenses against misbehaving dependencies.
///
/// ───── Why a separate file ─────
/// The other tests cover the normal paths and the declared error paths.
/// The 6 checks here all defend against a dependency that misbehaves or fails: a PSM that converts too little,
/// a token that returns false, an allowance stuck in the half window.
/// While dependencies behave, these checks never fire.
///
/// `PsmMock` only behaves correctly (it has no "pay short" switch), so this file builds misbehaving
/// dependencies of its own.
///
/// ───── One assertion per test ─────

/// A PSM that converts too little: `sellGem` pulls only part of the USDC (so the Converter is left with a
/// residue), and `buyGem` gives the recipient only part (so the recipient is paid short). A real PSM should not
/// do this, but the Converter's two balance checks exist for exactly this case.
contract CheatingPsm {
    uint256 public constant HALTED = type(uint256).max;

    address public immutable gem;
    address public immutable dai;
    address public immutable pocket;
    uint256 public immutable to18ConversionFactor;

    uint256 public tin;
    uint256 public tout;

    /// How much less is taken / given per call (in USDC units)
    uint256 public sellShort;
    uint256 public buyShort;

    constructor(address gem_, address dai_, address pocket_, uint256 to18_) {
        gem = gem_;
        dai = dai_;
        pocket = pocket_;
        to18ConversionFactor = to18_;
    }

    function setSellShort(uint256 v) external {
        sellShort = v;
    }

    function setBuyShort(uint256 v) external {
        buyShort = v;
    }

    function fundDai(uint256 a) external {
        ERC20Mock(dai).mint(address(this), a);
    }

    function fundPocket(uint256 a) external {
        ERC20Mock(gem).mint(pocket, a);
    }

    /// Pulls `sellShort` less USDC but still pays the DAI in full, so the Converter is left holding USDC
    function sellGem(address usr, uint256 gemAmt) external returns (uint256 daiOutWad) {
        daiOutWad = gemAmt * to18ConversionFactor;
        uint256 take = gemAmt - sellShort;
        require(ERC20Mock(gem).transferFrom(msg.sender, pocket, take), "gem in");
        require(ERC20Mock(dai).transfer(usr, daiOutWad), "dai out");
    }

    /// Takes the DAI in full but gives `buyShort` less USDC
    function buyGem(address usr, uint256 gemAmt) external returns (uint256 daiInWad) {
        daiInWad = gemAmt * to18ConversionFactor;
        require(ERC20Mock(dai).transferFrom(msg.sender, address(this), daiInWad), "dai in");
        require(ERC20Mock(gem).transferFrom(pocket, usr, gemAmt - buyShort), "gem out");
    }
}

/// A PSM whose `dai()` points to a different token
contract WrongDaiPsm {
    address public immutable gem;
    address public immutable dai;
    address public immutable pocket;
    uint256 public immutable to18ConversionFactor;

    constructor(address gem_, address wrongDai_, address pocket_, uint256 to18_) {
        gem = gem_;
        dai = wrongDai_;
        pocket = pocket_;
        to18ConversionFactor = to18_;
    }
}

/// Burns a set share of the gas, then refuses the ETH.
/// A failure counts as "the recipient ran itself out of gas" only if at most 1/64 of the gas from before the
/// call is left; an implementation that relaxes the threshold to 1/2 would misreport a refuser that burned
/// only 60% as OutOfGas.
contract BurnThenReject {
    /// Burns until only keepPct% of the gas it received is left, then refuses
    uint256 public keepPct = 30;

    function setKeepPct(uint256 v) external {
        keepPct = v;
    }

    receive() external payable {
        uint256 stop = (gasleft() * keepPct) / 100;
        while (gasleft() > stop) {}
        revert("no thanks");
    }
}

contract CvDeployer2 {
    function deploy(address usdc_, address dai_, address weth_, address psm_, address markets_, address staking_)
        external
        returns (Converter)
    {
        return new Converter(usdc_, dai_, weth_, psm_, markets_, staking_);
    }
}

contract ConverterDefensiveTest is TestBase, Fixture {
    address constant STAKING = address(0x57A0);
    address constant PAYER = address(0xBEEF);
    address constant TO = address(0x7011);
    address constant POCKET = address(0xB0C4E7); // stand-in address for the pocket

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        deployFixture();
    }

    /// Sets up a Converter wired to the misbehaving PSM. This test contract acts as MARKETS.
    function _withCheatingPsm() internal returns (Converter c, CheatingPsm p) {
        p = new CheatingPsm(address(usdc), address(stable), POCKET, 1e12); // not the Fixture's pocket (a PocketMock)
        vm.prank(POCKET);
        usdc.approve(address(p), type(uint256).max);
        p.fundDai(100_000_000e18);
        p.fundPocket(100_000_000e6);
        c = new Converter(address(usdc), address(stable), address(weth), address(p), address(this), STAKING);
        usdc.mint(PAYER, 10_000_000e6);
        vm.prank(PAYER);
        usdc.approve(address(c), type(uint256).max);
    }

    // ══════════════ PSM pulls too little: the Converter is left with a residue ══════════════

    /// Precondition: with an honest PSM this path works (otherwise the next test might only show that it
    /// always reverts)
    function test_premise_honest_psm_passes() public {
        (Converter c,) = _withCheatingPsm();
        c.pull(PAYER, 1_000e18, PayIn.USDC); // this test contract is MARKETS; no prank
        assertEq(usdc.balanceOf(address(c)), 0, "precondition: with an honest PSM the Converter keeps no USDC");
    }

    /// Pin: an implementation without the balance check after `sellGem` fails this test.
    /// WP Ch.9: the protocol itself only ever holds DAI and ETH and never retains USDC.
    function test_psm_leaving_residue_is_caught() public {
        (Converter c, CheatingPsm p) = _withCheatingPsm();
        p.setSellShort(1e6); // pulls 1 USDC too little
        vm.expectRevert(ConversionMismatch.selector);
        c.pull(PAYER, 1_000e18, PayIn.USDC);
    }

    function test_no_usdc_retained_after_the_revert() public {
        (Converter c, CheatingPsm p) = _withCheatingPsm();
        p.setSellShort(1e6);
        try c.pull(PAYER, 1_000e18, PayIn.USDC) {} catch {}
        assertEq(usdc.balanceOf(address(c)), 0, "whole call reverted; not a single wei of USDC left behind");
    }

    // ══════════════ PSM pays the recipient short ══════════════

    function test_premise_honest_psm_pays_in_full() public {
        (Converter c,) = _withCheatingPsm();
        stable.mint(address(c), 1_000e18);
        c.payUsdc(TO, 1_000e18);
        assertEq(usdc.balanceOf(TO), 1_000e6, "precondition: with an honest PSM the recipient is paid in full");
    }

    /// Pin: an implementation that relaxes `< u0 + g` to `< u0` fails this test. That check only means "the
    /// balance did not go down", so a PSM that pays nothing would also pass it.
    function test_short_payment_to_recipient_is_caught() public {
        (Converter c, CheatingPsm p) = _withCheatingPsm();
        stable.mint(address(c), 1_000e18);
        p.setBuyShort(1e6); // gives 1 USDC too little
        vm.expectRevert(ConversionMismatch.selector);
        c.payUsdc(TO, 1_000e18);
    }

    // ══════════════ A PSM with the wrong DAI cannot be deployed ══════════════

    /// Pin: an implementation without `|| ILitePSM(psm_).dai() != dai_` fails this test.
    /// The consequence would not be a failed deployment but a PSM with the wrong DAI deploying successfully:
    /// `sellGem` would pay out a stablecoin other than the system's, and all money in and out would be wired to
    /// the wrong token.
    ///
    /// Note: a constructor revert can only be caught across an external call (see the comment on `CvDeployer`
    /// in `Converter.t.sol`).
    function test_psm_with_wrong_dai_cannot_deploy() public {
        ERC20Mock otherDai = new ERC20Mock("Other", "OTH", 18);
        WrongDaiPsm bad = new WrongDaiPsm(address(usdc), address(otherDai), POCKET, 1e12);
        CvDeployer2 d = new CvDeployer2();
        vm.expectRevert(PsmMismatch.selector);
        d.deploy(address(usdc), address(stable), address(weth), address(bad), address(this), STAKING);
    }

    // ══════════════ Allowance stuck in the half window ══════════════

    /// The numbers are chosen on purpose: an implementation that relaxes `v < u` to `v < u / 2` is only caught
    /// when u/2 ≤ allowance < u. Here u = 1,000 USDC and the allowance is 600: the correct check reports
    /// ALLOWANCE_SHORT, the relaxed one reports OK. An allowance of 0 would pass either way (`0 < 500` still
    /// holds, so the relaxed check still reports the shortfall).
    function test_allowance_in_the_half_window_is_reported_short() public {
        (Converter c,) = _withCheatingPsm();
        vm.prank(PAYER);
        usdc.approve(address(c), 600e6);
        uint8 rail = c.usdcInStatus(PAYER, 1_000e18);
        assertEq(
            uint256(rail), uint256(uint8(Rail.ALLOWANCE_SHORT)), "allowance 600 does not cover 1000: must report short"
        );
    }

    /// The pre-check and execution must agree: when it reports short, the real call must fail
    function test_execution_agrees_with_the_precheck() public {
        (Converter c,) = _withCheatingPsm();
        vm.prank(PAYER);
        usdc.approve(address(c), 600e6);
        // How it fails is up to the token (ERC20Mock subtracts the allowance directly and panics on underflow;
        // real USDC has its own custom error); it is not the Converter's check.
        // What this test pins: when the pre-check reports short, execution really fails and nothing moves.
        uint256 b0 = stable.balanceOf(address(this));
        try c.pull(PAYER, 1_000e18, PayIn.USDC) {} catch {}
        assertEq(stable.balanceOf(address(this)), b0, "pre-check reports short, so execution must credit nothing");
    }

    /// Positive control: with enough allowance it reports OK (otherwise the two tests above might only show
    /// that it always reports short)
    function test_enough_allowance_reports_ok() public {
        (Converter c,) = _withCheatingPsm();
        uint8 rail = c.usdcInStatus(PAYER, 1_000e18);
        assertEq(uint256(rail), uint256(uint8(Rail.OK)), "positive control: reports OK with enough allowance");
    }

    // ══════════════ Refusal vs running out of gas: two errors that must not be mixed up ══════════════

    /// This test is a pin, and its numbers are computed.
    /// An implementation that relaxes the rule "at most 1/64 of the gas from before the call is left means the
    /// recipient ran out of gas" to 1/2 would misreport a refuser that burns only about 70% as
    /// `EthRecipientOutOfGas`: operators would add gas as the error suggests, the retry would fail again, and
    /// the error name would no longer point to the real cause.
    ///
    /// Only an outer remainder in (1/64, 1/2] tells the two apart: burning ~0 is a refusal under both thresholds,
    /// burning almost everything is OutOfGas under both, and keeping 30% is what separates them.
    function test_partial_burner_is_still_a_rejection() public {
        (Converter c,) = _withCheatingPsm();
        BurnThenReject r = new BurnThenReject();
        r.setKeepPct(30);
        weth.deposit{value: 1 ether}();
        weth.transfer(address(c), 1 ether);
        vm.expectRevert(abi.encodeWithSelector(EthRejected.selector, address(r)));
        c.payEth(address(r), 1 ether);
    }

    /// Positive control 1: a refuser that burns almost nothing is also `EthRejected`
    function test_plain_rejecter_is_a_rejection() public {
        (Converter c,) = _withCheatingPsm();
        BurnThenReject r = new BurnThenReject();
        r.setKeepPct(99);
        weth.deposit{value: 1 ether}();
        weth.transfer(address(c), 1 ether);
        vm.expectRevert(abi.encodeWithSelector(EthRejected.selector, address(r)));
        c.payEth(address(r), 1 ether);
    }

    /// Positive control 2: only a recipient that really burns all its gas gets `EthRecipientOutOfGas`.
    /// This shows the branch exists, so when the two tests above fail it is because of misclassification, not a
    /// missing branch.
    function test_full_burner_is_out_of_gas() public {
        (Converter c,) = _withCheatingPsm();
        BurnThenReject r = new BurnThenReject();
        r.setKeepPct(0);
        weth.deposit{value: 1 ether}();
        weth.transfer(address(c), 1 ether);
        vm.expectRevert(abi.encodeWithSelector(EthRecipientOutOfGas.selector, address(r)));
        c.payEth(address(r), 1 ether);
    }

    // ══════════════ Token returns false ══════════════

    /// Pin: an implementation that changes the check to `ret.length > 32` treats a token returning `false` as
    /// success. The pull never happened, yet Markets records the entry, crediting the user with money that
    /// never arrived.
    function test_token_returning_false_is_rejected() public {
        (Converter c,) = _withCheatingPsm();
        stable.mint(PAYER, 1_000e18);
        vm.prank(PAYER);
        stable.approve(address(c), type(uint256).max);
        stable.setReturnsFalse(true);
        vm.expectRevert(abi.encodeWithSelector(TokenTransferFailed.selector, address(stable)));
        c.pull(PAYER, 1_000e18, PayIn.STABLE);
    }

    function test_nothing_moved_when_the_token_lies() public {
        (Converter c,) = _withCheatingPsm();
        stable.mint(PAYER, 1_000e18);
        vm.prank(PAYER);
        stable.approve(address(c), type(uint256).max);
        uint256 before = stable.balanceOf(address(this)); // this contract is MARKETS, the recipient
        stable.setReturnsFalse(true);
        try c.pull(PAYER, 1_000e18, PayIn.STABLE) {} catch {}
        assertEq(stable.balanceOf(address(this)), before, "nothing credited when the token lies");
    }

    /// Positive control: with an honest token this path works
    function test_honest_token_passes() public {
        (Converter c,) = _withCheatingPsm();
        stable.mint(PAYER, 1_000e18);
        vm.prank(PAYER);
        stable.approve(address(c), type(uint256).max);
        c.pull(PAYER, 1_000e18, PayIn.STABLE);
        assertEq(stable.balanceOf(address(this)), 1_000e18, "positive control: a normal token works");
    }
}
