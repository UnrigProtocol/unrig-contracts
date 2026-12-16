// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Fixture} from "../base/Fixture.sol";
import {MAdminStub, MOracleStub, MLedgerStub, MOutcomeStub} from "../mocks/MarketsStubs.sol";
import {Markets} from "../../src/Markets.sol";
import {Converter} from "../../src/Converter.sol";
import {Token} from "../../src/Token.sol";
import {EarlyRewards} from "../../src/EarlyRewards.sol";
import {PayIn, PayOut, Record} from "../../src/interfaces/UnrigTypes.sol";

/// Gas on the Markets critical paths (minimum gasLimit found by bisection, plus actual usage).
/// Callees: the real Token (its reserve / release cold slots and the Reserved event are counted), the real Converter
/// with PsmMock (DAI pulled directly, USDC through sellGem); Admin / Oracle / StakeLedger / Outcome are stubs (on the
/// buy path the only Admin call is one promoterId staticcall, of the same order of cost in the stub and the real one).
/// Cold/warm convention: all scaffolding is in setUp, and the measured call is the first touch in this test
/// function's transaction, so the Mkt / Opt / Pos / um slots are all cold in the measured call.
contract MarketsGasTest is TestBase, Fixture {
    MAdminStub admin;
    MOracleStub oracle;
    MLedgerStub ledger;
    MOutcomeStub outcomeS;
    Token unrig;
    Converter conv;
    Markets markets;

    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant PROMO = address(0x9201);
    address constant FUND = address(0xEA41);
    address constant TREASURY = address(0x7A5E);

    uint256 constant T0 = 1_700_000_000;
    uint40 START;
    uint40 END;

    uint8 constant N = 4;
    uint32 PID; // PROMO's promoter ID

    uint256 constant BUY = 1_000e18;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployFixture();

        admin = new MAdminStub();
        oracle = new MOracleStub();
        ledger = new MLedgerStub();
        outcomeS = new MOutcomeStub();

        // Token and Converter both fix the Markets address in their constructors, and Markets needs both of theirs,
        // so compute the addresses first. Order: EarlyRewards(n) → unrig(n+1) → conv(n+2) → markets(n+3)
        address predTok = computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        address predicted = computeCreateAddress(address(this), vm.getNonce(address(this)) + 3);
        address er = address(new EarlyRewards(predTok));
        unrig = new Token(address(this), FUND, er, predicted);
        assertEq(address(unrig), predTok, "predicted token");
        conv = new Converter(address(usdc), address(stable), address(weth), address(psm), predicted, address(ledger));
        markets = new Markets(
            address(admin),
            address(this), // FACTORY = this test contract
            address(0x5E77), // SETTLEMENT (not called on the buy / exit paths)
            address(0xC1A1), // CLAIMS
            address(outcomeS),
            address(unrig),
            address(oracle),
            address(ledger),
            address(conv),
            address(stable),
            address(weth),
            true // NATIVE_WRAP: the `NATIVE_WRAP = true` configuration (wraps native ETH itself)
        );
        assertEq(address(markets), predicted, "predicted markets addr");

        PID = admin.addPromoter(PROMO);

        START = uint40(T0);
        END = uint40(T0 + 30 days);

        _prep(CREATOR);
        _prep(BOB);
        _prep(CAROL);
        _prep(address(this));

        // mid 1 has buy-ins; mid 2 is an empty market; mid 3 is an ETH market
        _register(0);
        _register(0);
        _register(1);

        // Seed positions in mid 1: this test contract holds one on option 0 (used by the exit and same-key tests)
        vm.warp(T0 + 1 hours);
        vm.prank(BOB);
        markets.buyIn(1, 0, BUY, address(0), PayIn.STABLE);
        vm.warp(T0 + 2 hours);
        vm.prank(CAROL);
        markets.buyIn(1, 1, BUY, address(0), PayIn.STABLE);
        vm.warp(T0 + 3 hours);
        markets.buyIn(1, 0, BUY, address(0), PayIn.STABLE);
        vm.warp(T0 + 4 hours);
        markets.buyIn(1, 2, BUY, PROMO, PayIn.STABLE);

        vm.warp(T0 + 5 hours);
    }

    function _prep(address who) internal {
        stable.mint(who, 10_000_000e18);
        usdc.mint(who, 10_000_000e6);
        vm.deal(who, 1_000 ether);
        vm.startPrank(who);
        stable.approve(address(conv), type(uint256).max);
        usdc.approve(address(conv), type(uint256).max);
        vm.stopPrank();
    }

    function _register(uint8 assetIdx) internal returns (uint256 mid) {
        Record memory r;
        r.creator = CREATOR;
        r.assetIdx = assetIdx;
        r.startTime = uint40(T0);
        r.endTime = uint40(T0 + 30 days);
        r.n = N;
        r.textHash = keccak256("t");
        r.textLength = 1;
        r.chunks = new address[](0);
        mid = markets.registerMarket(r, PayIn.STABLE);
    }

    // ══════════════ Buy-in ══════════════

    /// First buy-in in a market: Mkt's G/T slots, Opt, Pos and um are all cold, and so are Token's held/tally
    function test_gas_buy_in_first_in_market() public {
        bytes memory d = abi.encodeCall(Markets.buyIn, (2, 0, BUY, address(0), PayIn.STABLE));
        uint256 g = gasBefore();
        (bool ok,) = address(markets).call(d);
        uint256 used = gasAfter(g);
        assertTrue(ok, "buyAmt");
        uint256 lim = minGasLimit(address(markets), d, 100_000, 3_000_000);
        assertUnderCap(lim, "buyIn first-in-market");
        reportGas("buyIn DAI first in market (all cold)", used, lim);
    }

    /// A new user's first buy-in on an option that already has buy-ins: Opt is already set, Pos is all cold
    function test_gas_buy_in_new_key_used_option() public {
        vm.prank(BOB);
        bytes memory d = abi.encodeCall(Markets.buyIn, (1, 1, BUY, address(0), PayIn.STABLE));
        uint256 g = gasBefore();
        (bool ok,) = address(markets).call(d);
        uint256 used = gasAfter(g);
        assertTrue(ok, "buyAmt");
        uint256 lim = minGasLimit(address(markets), d, 100_000, 3_000_000);
        reportGas("buyIn DAI used option, new position key", used, lim);
    }

    /// Another buy-in on the same key (user, option, pid): merged into a weighted-average entry snapshot; all three
    /// Pos fields are already nonzero
    function test_gas_buy_in_same_key_again() public {
        bytes memory d = abi.encodeCall(Markets.buyIn, (1, 0, BUY, address(0), PayIn.STABLE));
        uint256 g = gasBefore();
        (bool ok,) = address(markets).call(d);
        uint256 used = gasAfter(g);
        assertTrue(ok, "buyAmt");
        uint256 lim = minGasLimit(address(markets), d, 100_000, 3_000_000);
        reportGas("buyIn DAI same key again", used, lim);
    }

    /// With a promoter: four more slot writes, Promo(Wr,Sr) and Opt(Wp,Dp)
    function test_gas_buy_in_with_promoter() public {
        bytes memory d = abi.encodeCall(Markets.buyIn, (1, 3, BUY, PROMO, PayIn.STABLE));
        uint256 g = gasBefore();
        (bool ok,) = address(markets).call(d);
        uint256 used = gasAfter(g);
        assertTrue(ok, "buyAmt");
        uint256 lim = minGasLimit(address(markets), d, 100_000, 3_000_000);
        reportGas("buyIn DAI with promoter (new option)", used, lim);
    }

    /// USDC rail: one extra PSM sellGem
    function test_gas_buy_in_usdc_rail() public {
        bytes memory d = abi.encodeCall(Markets.buyIn, (1, 1, BUY, address(0), PayIn.USDC));
        uint256 g = gasBefore();
        (bool ok,) = address(markets).call(d);
        uint256 used = gasAfter(g);
        assertTrue(ok, "buyAmt");
        uint256 lim = minGasLimit(address(markets), d, 100_000, 3_000_000);
        reportGas("buyIn USDC rail (via PSM)", used, lim);
    }

    /// ETH market: one extra price staticcall + WETH deposit
    function test_gas_buy_in_eth_market() public {
        uint256 amt = 1 ether;
        uint256 g = gasBefore();
        markets.buyIn{value: amt}(3, 0, amt, address(0), PayIn.ETH);
        uint256 used = gasAfter(g);
        reportGas("buyIn ETH market first buy-in (incl. wrapping)", used, 0);
    }

    // ══════════════ Exit ══════════════

    function test_gas_exit_partial() public {
        bytes memory d = abi.encodeCall(Markets.exit, (1, 0, 0, BUY / 2, NO_MIN_NET, PayOut(false, false)));
        uint256 g = gasBefore();
        (bool ok,) = address(markets).call(d);
        uint256 used = gasAfter(g);
        assertTrue(ok, "exit");
        uint256 lim = minGasLimit(address(markets), d, 80_000, 3_000_000);
        assertUnderCap(lim, "exit partial");
        reportGas("exit partial (DAI paid directly)", used, lim);
    }

    function test_gas_exit_full() public {
        bytes memory d = abi.encodeCall(Markets.exit, (1, 0, 0, BUY, NO_MIN_NET, PayOut(false, false)));
        // One-shot call (the position is gone after a full exit): snapshot, measure, then restore; otherwise the
        // bisection's upper-bound probe always fails
        uint256 snap = vm.snapshotState();
        uint256 g = gasBefore();
        (bool ok,) = address(markets).call(d);
        uint256 used = gasAfter(g);
        assertTrue(ok, "exit");
        vm.revertToState(snap);
        uint256 lim = minGasLimit(address(markets), d, 80_000, 3_000_000);
        reportGas("exit full (DAI paid directly)", used, lim);
    }

    function test_gas_exit_to_usdc() public {
        bytes memory d = abi.encodeCall(Markets.exit, (1, 0, 0, BUY / 2, NO_MIN_NET, PayOut(true, false)));
        uint256 g = gasBefore();
        (bool ok,) = address(markets).call(d);
        uint256 used = gasAfter(g);
        assertTrue(ok, "exit");
        uint256 lim = minGasLimit(address(markets), d, 80_000, 3_000_000);
        reportGas("exit partial (paid out as USDC)", used, lim);
    }

    // ══════════════ Wrap-up and views ══════════════

    function test_gas_finalize_option() public {
        vm.warp(uint256(END) + 1);
        bytes memory d = abi.encodeCall(Markets.finalizeOption, (1, 0));
        uint256 snap = vm.snapshotState();
        uint256 g = gasBefore();
        (bool ok,) = address(markets).call(d);
        uint256 used = gasAfter(g);
        assertTrue(ok, "finalize");
        vm.revertToState(snap);
        uint256 lim = minGasLimit(address(markets), d, 50_000, 2_000_000);
        reportGas("finalizeOption option without promoter", used, lim);

        (ok,) = address(markets).call(d);
        assertTrue(ok, "finalize again after revert");
        bytes memory d2 = abi.encodeCall(Markets.finalizeOption, (1, 2));
        uint256 g2 = gasBefore();
        (bool ok2,) = address(markets).call(d2);
        uint256 used2 = gasAfter(g2);
        assertTrue(ok2, "finalize 2");
        reportGas("finalizeOption option with promoter (warm Mkt)", used2, 0);
    }

    function test_gas_register_market() public {
        Record memory r;
        r.creator = CREATOR;
        r.assetIdx = 0;
        r.startTime = uint40(T0);
        r.endTime = uint40(T0 + 30 days);
        r.n = N;
        r.textHash = keccak256("t2");
        r.textLength = 1;
        r.chunks = new address[](0);
        uint256 g = gasBefore();
        markets.registerMarket(r, PayIn.STABLE);
        uint256 used = gasAfter(g);
        reportGas("registerMarket (no text chunks)", used, 0);
    }

    function test_gas_views() public {
        uint256 g = gasBefore();
        markets.quoteBuyIn(1, 0, BUY);
        reportGas("quoteBuyIn", gasAfter(g), 0);

        g = gasBefore();
        markets.quoteExit(1, address(this), 0, 0, BUY / 2);
        reportGas("quoteExit", gasAfter(g), 0);

        g = gasBefore();
        markets.optionView(1, 0);
        reportGas("optionView", gasAfter(g), 0);

        g = gasBefore();
        markets.positionView(1, address(this), 0, 0);
        reportGas("positionView", gasAfter(g), 0);

        g = gasBefore();
        markets.weightView(1);
        reportGas("weightView", gasAfter(g), 0);

        g = gasBefore();
        markets.marketView(1);
        reportGas("marketView (incl. cold Outcome call)", gasAfter(g), 0);

        g = gasBefore();
        markets.settleInputs(1, 0);
        reportGas("settleInputs", gasAfter(g), 0);

        g = gasBefore();
        markets.claimInputs(1, address(this), 0, 0, 0);
        reportGas("claimInputs POSITION_WIN", gasAfter(g), 0);
    }

    receive() external payable {}
}
