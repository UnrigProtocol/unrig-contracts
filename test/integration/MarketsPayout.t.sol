// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Vm} from "../base/Vm.sol";
import {Fixture} from "../base/Fixture.sol";
import {MOracleStub, MOutcomeStub} from "../mocks/MarketsStubs.sol";
import {VotingStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {Markets} from "../../src/Markets.sol";
import {Converter} from "../../src/Converter.sol";
import {Token} from "../../src/Token.sol";
import {EarlyRewards} from "../../src/EarlyRewards.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";
import {PayIn, Record, SettleOrder, Debit, PayOut, Receipt} from "../../src/interfaces/UnrigTypes.sol";
import {MarketInfo} from "../../src/interfaces/LensTypes.sol";

/// Admin stub: Markets reads the promoter registry, `treasury` and `team`; Staking reads `nowTs` / `uAt`.
contract PayAdmin {
    address public treasury = address(0x7A5E);
    address public team = address(0x7EA1);
    mapping(address => uint32) internal _pid;
    mapping(uint32 => address) internal _at;
    uint32 public promoterCount;

    function setTreasury(address a) external {
        treasury = a;
    }

    function setTeam(address a) external {
        team = a;
    }

    function addPromoter(address a) external returns (uint32 id) {
        id = ++promoterCount;
        _pid[a] = id;
        _at[id] = a;
    }

    function umaAdapter() external pure returns (address) {
        return address(0);
    }

    function promoterId(address a) external view returns (uint32) {
        return _pid[a];
    }

    function promoterAt(uint32 id) external view returns (address) {
        return _at[id];
    }
}

/// The payout half of Markets (`applySettlement`, `payClaims`).
///
/// `test/unit/Settlement.t.sol` uses `MarketsStub`, so no money actually moves there;
/// `test/gas/MarketsGas.t.sol` only measures gas.
///
/// This file sets SETTLEMENT to the test contract itself so it can hand-build orders against the three pool
/// guards (option pool, bond pool, reservation) and check the actual transfers to the six recipient directions.
/// Where the numbers in an order come from is not this file's concern (`Settlement.t.sol` covers that);
/// the path from numbers computed by the real Settlement all the way into Staking is in
/// `test/integration/ZeroWinnerStakeShare.t.sol`.
contract MarketsPayoutTest is TestBase, Fixture {
    PayAdmin admin;
    MOracleStub oracle;
    MOutcomeStub outcomeS;
    VotingStub voting;
    Token unrig;
    EarlyRewards earlyR;
    Converter conv;
    Markets markets;
    StakingOracleHarness stk;
    ERC20Mock a1;

    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant FUND0 = address(0xEC0F); // Ecosystem Fund (the only premint recipient in the Token constructor)
    address constant TREASURY0 = address(0x7A5E);
    address constant TEAM0 = address(0x7EA1);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;
    uint40 START;
    uint40 END;
    uint256 constant MID = 1;
    uint256 MID_ETH;
    uint256 constant BUY = 1_000e18;
    uint256 constant BOND_CONST = 100e18; // 100 per bond (WP Ch.3)

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        deployFixture();

        admin = new PayAdmin();
        oracle = new MOracleStub();
        outcomeS = new MOutcomeStub();
        voting = new VotingStub();
        a1 = new ERC20Mock("WETH-reward", "WETHR", 18);

        // Deploy order: earlyR → unrig → stk → conv → markets, so Token lands at nonce + 1 and Markets at nonce + 4.
        // Markets reads earlyRewards() from Token in its constructor, calls allocate on it at settlement and credit
        // at claim time, so this needs a real EarlyRewards.
        address predToken = computeCreateAddress(address(this), nonceHint() + 1);
        address predicted = computeCreateAddress(address(this), nonceHint() + 4);
        earlyR = new EarlyRewards(predToken);
        unrig = new Token(address(this), FUND0, address(earlyR), predicted);
        assertEq(address(unrig), predToken, "predicted token");
        stk = new StakingOracleHarness(
            StakingCfg({
                voting: address(voting),
                token: address(unrig),
                asset0: address(stable),
                asset1: address(a1),
                converter: address(0xC0f7),
                ledger: address(0),
                staking: address(0),
                u0: U0,
                minterIndex: 0
            })
        );
        conv = new Converter(address(usdc), address(stable), address(weth), address(psm), predicted, address(stk));
        markets = new Markets(
            address(admin),
            address(this), // FACTORY
            address(this), // SETTLEMENT = this contract, so the test can hand-build orders
            address(this), // CLAIMS is this contract too
            address(outcomeS),
            address(unrig),
            address(oracle),
            address(stk),
            address(conv),
            address(stable),
            address(weth),
            true
        );
        assertEq(address(markets), predicted, "predicted markets");

        START = uint40(T0);
        END = uint40(T0 + 30 days);
        _prep(CREATOR);
        _prep(BOB);
        _prep(CAROL);
        _prep(address(this));
        _register();

        vm.warp(T0 + 1 hours);
        vm.prank(BOB);
        markets.buyIn(MID, 0, BUY, address(0), PayIn.STABLE);
        vm.warp(T0 + 2 hours);
        vm.prank(CAROL);
        markets.buyIn(MID, 1, BUY, address(0), PayIn.STABLE);

        // BOB exits part of his position to make `penaltyPool > 0` and `penaltyReserved > 0`.
        // Otherwise the second term of the option pool cap `totalPrincipal + penaltyPool` is always 0, and the
        // "settlement clears the penalty reservation" assertions are 0 == 0: deleting `m.penaltyReserved = 0` in
        // `applySettlement` would still pass.
        vm.warp(T0 + 4 hours);
        vm.prank(BOB);
        markets.exit(MID, 0, 0, BUY / 2, 0, PayOut(false, false));

        // Add a second bond entry (through the OUTCOME entry point). If `bondEntries` were always 1, the
        // multiplier in `entries × BOND` would go untested: a cap written as a bare `BOND` would still pass.
        vm.prank(address(outcomeS));
        markets.depositBond(MID, CAROL, 1, PayIn.STABLE);

        // A second, ETH-denominated market: it shows that "the option pool pays in the settlement asset" and
        // "the bond pool always pays in STABLE" are separate rules. In a DAI market both are the same token, so
        // the bond rule would go untested.
        Record memory r2;
        r2.creator = CREATOR;
        r2.assetIdx = 1;
        r2.startTime = START;
        r2.endTime = END;
        r2.n = 3;
        r2.textHash = keccak256("mp2");
        r2.textLength = 1;
        r2.chunks = new address[](0);
        MID_ETH = markets.registerMarket(r2, PayIn.STABLE);
        vm.warp(T0 + 3 hours);
        vm.prank(BOB);
        markets.buyIn{value: 3 ether}(MID_ETH, 0, 3 ether, address(0), PayIn.ETH);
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

    function _register() internal returns (uint256 mid) {
        Record memory r;
        r.creator = CREATOR;
        r.assetIdx = 0;
        r.startTime = START;
        r.endTime = END;
        r.n = 4;
        r.textHash = keccak256("mp");
        r.textLength = 1;
        r.chunks = new address[](0);
        mid = markets.registerMarket(r, PayIn.STABLE);
    }

    function _zero() internal pure returns (SettleOrder memory) {
        return SettleOrder(0, 0, 0, 0, 0, 0, 0, 0);
    }

    // ══════════════ Actual payments and conservation ══════════════

    /// Balance snapshot, packed into a struct: as separate locals it hits the legacy pipeline's stack limit
    struct Snap {
        uint256 mBal;
        uint256 tr;
        uint256 tm;
        uint256 stk;
        uint256 minted;
        uint256 held;
        uint128 injected;
        uint256 trAt;
        uint256 tmAt;
        uint256 mU;
        uint256 optionPoolPaid;
        uint256 bondPaid;
        uint256 reserved;
    }

    function _snap() internal view returns (Snap memory s) {
        s.mBal = stable.balanceOf(address(markets));
        s.tr = stable.balanceOf(TREASURY0);
        s.tm = stable.balanceOf(TEAM0);
        s.stk = stable.balanceOf(address(stk));
        s.minted = unrig.minted();
        s.held = unrig.heldOf(address(markets));
        (s.injected,) = stk.xFlow(0);
        s.trAt = unrig.balanceOf(TREASURY0); // compare deltas (the treasury has no premint, so this is 0 here)
        s.tmAt = unrig.balanceOf(TEAM0);
        s.mU = unrig.balanceOf(address(markets));
        (, s.optionPoolPaid, s.bondPaid,, s.reserved,,) = _mkt();
    }

    /// One payment to each of five recipient directions (the team gets no share of the protocol fee): the Markets
    /// asset balance drops by exactly their sum, each recipient gains exactly its own amount, the pool accounts
    /// advance accordingly and the reservation is cleared.
    function test_applySettlement_pays_exactly_and_conserves() public {
        Snap memory b = _snap();
        assertTrue(b.reserved > 0, "precondition: this market has a reservation");
        (,,,,, uint256 penResBefore,) = _mkt();
        assertTrue(
            penResBefore > 0,
            "precondition: penalty reservation is nonzero before settlement (else the 'cleared' check is 0 == 0)"
        );

        SettleOrder memory o = _zero();
        o.stake = 120e18;
        o.treasury = 75e18;
        o.zeroWinnerRest = 30e18;
        o.mintVault = b.reserved / 4;
        o.mintTreasury = b.reserved / 8;
        o.mintTeam = b.reserved / 16;

        markets.applySettlement(MID, o);

        uint256 out = o.stake + o.treasury + o.zeroWinnerRest;
        // (1) Asset side
        assertEq(b.mBal - stable.balanceOf(address(markets)), out, "Markets dropped by exactly the sum of payments");
        assertEq(
            stable.balanceOf(TREASURY0) - b.tr,
            o.treasury + o.zeroWinnerRest,
            "treasury received treasury + zeroWinnerRest"
        );
        assertEq(stable.balanceOf(TEAM0), b.tm, "team gets no protocol fee: not a single wei received");
        assertEq(stable.balanceOf(address(stk)) - b.stk, o.stake, "staking received stake");

        // (2) Staking side: the transfer is booked in the same call (`inject` right after the send in
        // `applySettlement`)
        (uint128 inj1,) = stk.xFlow(0);
        assertEq(uint256(inj1 - b.injected), o.stake, "injected amount == transferred amount");

        // (3) Minting: the three shares add up to the minted amount, and the whole reservation is released,
        // not a single wei left held
        assertEq(
            unrig.minted() - b.minted, o.mintVault + o.mintTreasury + o.mintTeam, "minted == sum of the three shares"
        );
        assertEq(b.held - unrig.heldOf(address(markets)), b.reserved, "whole reservation released, none held");
        assertEq(unrig.balanceOf(address(markets)) - b.mU, o.mintVault, "vault share stays in Markets");
        assertEq(unrig.balanceOf(TREASURY0) - b.trAt, o.mintTreasury, "treasury share");
        assertEq(unrig.balanceOf(TEAM0) - b.tmAt, o.mintTeam, "team share (the team's 5% of minting still applies)");

        // (3') Early Rewards: nothing minted before (minted starts at 0) and this mint is entirely below the 1B
        // line, so this market books floor(trader + creator share × 6.25) under Markets' name. Early Rewards are
        // not minted and do not enter totalSupply.
        uint256 wantEarly = o.mintVault * 625 / 100;
        // Literal anchor: two buy-ins each reserve 10 × 1000 = 20000; when BOB exits 500, 10x the net-proceeds
        // part is released, so reservation = 15000 + 10 × penalty, with
        // penalty = B·ln(M/(M−h)) = 1000·ln(2000/1500) = 1000·ln(4/3) (WP Ch.1, "1.2 Early Exit and Penalty Pricing").
        //   Exact: 10 × 1000·ln(4/3) = 2876.820724517809274392…, reservation = 17876.820724517809274392…e18
        //   (rounded …274392).
        //   Implementation: 17876820724517809290000, 15608 wei above the exact value. The gap comes from the
        //   fixed-point math: ExitMath computes the penalty with an 18-decimal fixed-point ln and rounds up
        //   (penalty 287.682072451780929e18 vs the exact …927439…, about 1561 wei more), then x10 into the reservation.
        //   This anchors the implementation's fixed-point value (same approach as MarketsRefundOwed.t.sol) so the
        //   input to wantEarly below cannot drift; the penalty's rounding direction is covered by the ExitMath tests.
        assertEq(
            b.reserved,
            17876820724517809290000,
            unicode"anchor: implementation fixed-point reservation (exact …274392, 15608 wei apart, see above)"
        );
        assertEq(wantEarly, 27932532382059077015625, unicode"anchor: ⌊reservation / 4⌋ × 6.25");
        assertEq(earlyR.allocated(), wantEarly, unicode"Early Rewards: booked = participant share × 6.25");
        assertEq(earlyR.heldOf(address(markets)), wantEarly, "Early Rewards: booked under Markets");
        assertEq(unrig.earlyRewardsMinted(), 0, "Early Rewards: nothing minted at settlement");

        // (4) Pool accounts
        Snap memory a = _snap();
        assertEq(a.optionPoolPaid - b.optionPoolPaid, out, "optionPoolPaid advances by exactly the sum");
        assertEq(a.bondPaid, b.bondPaid, "bond pool untouched");
        assertEq(a.reserved, 0, "reservation cleared");
        (,,,,, uint256 penRes, bool applied) = _mkt();
        assertEq(penRes, 0, "penalty reservation cleared");
        assertTrue(applied, "applied");

        // (5) Cannot settle twice
        vm.expectRevert(abi.encodeWithSignature("AlreadyApplied(uint256)", MID));
        markets.applySettlement(MID, o);
    }

    /// Settlement of an ETH-denominated market: the ETH branch of `_asset(assetIdx)`
    /// (in a DAI market `STABLE` and the bond token are the same, so "the option pool pays in the settlement
    /// asset, the bond pool always in STABLE" is untested there).
    ///
    /// Within one settlement, all three must hold:
    ///   (1) `stake` / `treasury` / `zeroWinnerRest` are paid in WETH;
    ///   (2) `bondToTreasury` / `creatorBondToTreasury` are paid in STABLE;
    ///   (3) the two pools' accounts do not mix.
    function test_applySettlement_eth_market_pays_in_eth_but_bond_in_stable() public {
        assertEq(markets.marketView(MID_ETH).asset, address(weth), "precondition: this market is ETH-denominated");

        uint256 trW0 = weth.balanceOf(TREASURY0);
        uint256 tmW0 = weth.balanceOf(TEAM0);
        uint256 stkW0 = weth.balanceOf(address(stk));
        uint256 trS0 = stable.balanceOf(TREASURY0);
        uint256 mkW0 = weth.balanceOf(address(markets));
        uint256 mkS0 = stable.balanceOf(address(markets));

        SettleOrder memory o = _zero();
        o.stake = 0.4 ether;
        o.treasury = 0.3 ether;
        o.bondToTreasury = 100e18; // paid in STABLE (this market has only the creator's bond)
        markets.applySettlement(MID_ETH, o);

        // (1) Option pool payments settle in WETH
        assertEq(weth.balanceOf(address(stk)) - stkW0, 0.4 ether, "staking received WETH");
        assertEq(weth.balanceOf(TREASURY0) - trW0, 0.3 ether, "treasury payment is WETH too");
        assertEq(weth.balanceOf(TEAM0), tmW0, "team gets no protocol fee: not a single wei of WETH");
        assertEq(mkW0 - weth.balanceOf(address(markets)), 0.7 ether, "Markets WETH dropped by exactly this");

        // (2) The bond payment is always STABLE; only an ETH-denominated market can tell this apart
        assertEq(stable.balanceOf(TREASURY0) - trS0, 100e18, "bond paid out in STABLE, not WETH");
        assertEq(mkS0 - stable.balanceOf(address(markets)), 100e18, "Markets STABLE dropped by exactly this payment");

        // (3) Each pool keeps its own account
        assertEq(markets.marketView(MID_ETH).optionPoolPaid, 0.7 ether, "optionPoolPaid");
        assertEq(markets.marketView(MID_ETH).bondPaid, 100e18, "bondPaid");
    }

    /// `creatorBondToTreasury` is nonzero: otherwise dropping that term from the `bondPaid` sum entirely would
    /// still pass (and the bond pool guard would lose a term).
    ///
    /// This test also pins `unrigIn == o.mintVault`: the claim-side UNRIG pool cap reads it (the
    /// `paid > m.unrigIn` check in `payClaims`), so writing `mintTreasury` or `mintVault + mintTreasury` would
    /// give the claim side the wrong cap.
    function test_creator_bond_and_unrigIn_are_recorded() public {
        uint256 entries = _bondEntries();
        (,,,, uint256 reserved0,,) = _mkt();
        uint256 tr0 = stable.balanceOf(TREASURY0);

        SettleOrder memory o = _zero();
        o.bondToTreasury = BOND_CONST;
        o.creatorBondToTreasury = BOND_CONST; // nonzero, and a separate field from the one above
        o.mintVault = reserved0 / 4;
        o.mintTreasury = reserved0 / 8;
        o.mintTeam = reserved0 / 16;
        assertTrue(o.creatorBondToTreasury > 0 && o.mintVault > 0, "precondition: both are nonzero");
        assertTrue(entries * BOND_CONST >= o.bondToTreasury + o.creatorBondToTreasury, "precondition: pool can pay");

        markets.applySettlement(MID, o);

        // Both payments actually went out, and both count toward bondPaid
        assertEq(stable.balanceOf(TREASURY0) - tr0, 2 * BOND_CONST, "both bond payments reached the treasury");
        assertEq(markets.marketView(MID).bondPaid, 2 * BOND_CONST, "bondPaid includes both");

        // `unrigIn` records only the vault share
        assertEq(
            markets.marketView(MID).unrigIn, o.mintVault, "unrigIn == mintVault (the claim-side UNRIG cap reads it)"
        );
        assertTrue(o.mintVault != o.mintVault + o.mintTreasury, "the three shares differ, so a wrong one is detectable");
        assertEq(unrig.balanceOf(address(markets)) - 0, o.mintVault, "what stays in Markets is exactly that share");
    }

    /// Only SETTLEMENT can call it
    function test_applySettlement_only_settlement() public {
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSignature("OnlySettlement()"));
        markets.applySettlement(MID, _zero());
    }

    /// Option pool guard: paying more than principal + penalty pool reverts with `MarketPoolShort(mid, BUY)`;
    /// the boundary is the payment that empties the pool exactly, and it must go through.
    function test_option_pool_guard_is_exactly_at_the_pool() public {
        (uint256 totalPrincipal,,, uint256 penaltyPool,,,) = _mkt();
        assertTrue(penaltyPool > 0, "precondition: second term nonzero (else this test only checks totalPrincipal)");
        uint256 cap = totalPrincipal + penaltyPool;

        SettleOrder memory over = _zero();
        over.treasury = cap + 1;
        vm.expectRevert(abi.encodeWithSignature("MarketPoolShort(uint256,uint8)", MID, uint8(0)));
        markets.applySettlement(MID, over);

        SettleOrder memory exact = _zero();
        exact.treasury = cap;
        uint256 tr0 = stable.balanceOf(TREASURY0);
        markets.applySettlement(MID, exact); // empties the pool exactly: goes through
        assertEq(stable.balanceOf(TREASURY0) - tr0, cap, "the exact payment actually went out");
    }

    /// Bond pool guard: `bondEntries × BOND` is the cap
    function test_bond_pool_guard() public {
        uint256 entries = _bondEntries();
        assertTrue(entries >= 2, "precondition: at least two bonds (with one, the multiplier goes untested)");

        SettleOrder memory over = _zero();
        over.bondToTreasury = entries * BOND_CONST + 1;
        vm.expectRevert(abi.encodeWithSignature("MarketPoolShort(uint256,uint8)", MID, uint8(1)));
        markets.applySettlement(MID, over);

        SettleOrder memory exact = _zero();
        exact.bondToTreasury = entries * BOND_CONST;
        uint256 tr0 = stable.balanceOf(TREASURY0);
        markets.applySettlement(MID, exact);
        assertEq(stable.balanceOf(TREASURY0) - tr0, entries * BOND_CONST, "the bond payment actually went out too");
    }

    /// Reservation guard: the three mint shares together must not exceed this market's reservation
    function test_mint_cannot_exceed_reservation() public {
        (,,,, uint256 reserved0,,) = _mkt();
        SettleOrder memory o = _zero();
        o.mintVault = reserved0 + 1;
        vm.expectRevert(
            abi.encodeWithSignature("ReserveMismatch(uint256,uint256,uint256)", reserved0 + 1, reserved0, reserved0)
        );
        markets.applySettlement(MID, o);

        SettleOrder memory ok = _zero();
        ok.mintVault = reserved0; // uses the reservation exactly
        uint256 mU0 = unrig.balanceOf(address(markets));
        markets.applySettlement(MID, ok);
        assertEq(unrig.balanceOf(address(markets)) - mU0, reserved0, "using it exactly goes through");
    }

    /// When less is minted than reserved, the unused part of the reservation is still released in full (not
    /// just the minted amount). An implementation that releases only mintSum would lock the difference in
    /// Markets' held amount forever.
    function test_whole_reservation_is_released_even_when_mint_is_less() public {
        (,,,, uint256 reserved0,,) = _mkt();
        SettleOrder memory o = _zero();
        o.mintVault = reserved0 / 3; // mint only a third

        uint256 totalHeld0 = unrig.totalHeld();
        uint256 held0 = unrig.heldOf(address(markets));
        markets.applySettlement(MID, o);
        // Compare deltas: the other market's reservation is still held, so the absolute value is not 0
        assertEq(held0 - unrig.heldOf(address(markets)), reserved0, "this market's whole reservation released");
        assertEq(totalHeld0 - unrig.totalHeld(), reserved0, "global held amount dropped by the whole of it too");
        assertEq(unrig.minted(), o.mintVault, "only a third minted (nothing minted before)");
    }

    function test_recipients_are_read_at_settlement_time() public {
        address newTr = address(0x7A5F);
        address newTm = address(0x7EA2);
        admin.setTreasury(newTr);
        admin.setTeam(newTm);

        uint256 oldTr = stable.balanceOf(TREASURY0);
        uint256 oldTm = stable.balanceOf(TEAM0);
        SettleOrder memory o = _zero();
        o.treasury = 50e18;
        o.mintTeam = 1e18; // the team only shares in minting: it receives $UNRIG, not protocol fee
        markets.applySettlement(MID, o);

        assertEq(stable.balanceOf(newTr), 50e18, "new treasury received it");
        assertEq(stable.balanceOf(newTm), 0, "new team gets no protocol fee");
        assertEq(unrig.balanceOf(newTm), 1e18, "new team received the minted share");
        assertEq(stable.balanceOf(TREASURY0), oldTr, "old treasury gained not a single wei");
        assertEq(stable.balanceOf(TEAM0), oldTm, "old team gained not a single wei");
    }

    /// All-zero order: no `Paid` event, no minting, no staking injection, but the market is still marked applied
    function test_zero_order_pays_nothing_but_marks_applied() public {
        (,,,, uint256 reserved0,,) = _mkt();
        uint256 minted0 = unrig.minted();
        (uint128 inj0,) = stk.xFlow(0);
        uint256 mBal0 = stable.balanceOf(address(markets));

        uint256 held0 = unrig.heldOf(address(markets));
        markets.applySettlement(MID, _zero());

        assertEq(stable.balanceOf(address(markets)), mBal0, "not a single wei paid");
        assertEq(unrig.minted(), minted0, "nothing minted");
        (uint128 inj1,) = stk.xFlow(0);
        assertEq(uint256(inj1), uint256(inj0), "nothing injected into staking");
        assertEq(held0 - unrig.heldOf(address(markets)), reserved0, "but the reservation is still fully released");
        assertTrue(reserved0 > 0, "(precondition: there was a reservation)");
        (,,,,,, bool applied) = _mkt();
        assertTrue(applied, "marked applied");
    }

    // ══════════════ payClaims: role → pool → token ══════════════
    //
    // This is the only payout entry point in the whole system.
    // Mapping (`payClaims`):
    //   role 1 TRADER / 2 REFUND / 5 CREATOR / 6 PROMOTER → option pool, token = market's settlement asset
    //   role 3 BOND_HOLDER / 4 CREATOR_BOND               → bond pool, token always STABLE
    //   role 7/8/9, the three _UNRIG roles                → $UNRIG pool, token = TOKEN
    //   role 0 and ≥ 10 → `InvalidRole`; amount == 0 → skipped, no event
    //
    // "The bond pool is always STABLE" is untested in a pure DAI market (same token), so the tests below use
    // the ETH-denominated market to tell them apart.

    function _one(uint256 mid, uint8 role, uint256 amount) internal pure returns (Debit[] memory d) {
        d = new Debit[](1);
        d[0] = Debit(mid, role, amount);
    }

    /// Pays one debit and captures (role, token, amount) from its `Paid` event
    function _pay(uint256 mid, uint8 role, uint256 amount)
        internal
        returns (uint8 gotRole, address gotAsset, uint256 gotAmt)
    {
        vm.recordLogs();
        markets.payClaims(BOB, _one(mid, role, amount), PayOut(false, false));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 TOP = keccak256("Paid(uint256,address,uint8,address,uint256)");
        uint256 n;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter != address(markets) || logs[i].topics[0] != TOP) continue;
            ++n;
            (gotRole, gotAsset, gotAmt) = abi.decode(logs[i].data, (uint8, address, uint256));
        }
        assertEq(n, 1, "exactly one Paid");
    }

    struct PaySnap {
        uint256 buyAmt;
        uint256 bond;
        uint256 unrigPool;
        uint256 sb;
        uint256 wb;
        uint256 ub;
    }

    function _paySnap(uint256 mid) internal view returns (PaySnap memory s) {
        s.buyAmt = markets.marketView(mid).optionPoolPaid;
        s.bond = markets.marketView(mid).bondPaid;
        s.unrigPool = markets.marketView(mid).unrigPaid;
        s.sb = stable.balanceOf(BOB);
        s.wb = weth.balanceOf(BOB);
        s.ub = unrig.balanceOf(BOB);
    }

    /// Asserts together which pool account a payment advances and which token the recipient receives
    /// (locals packed into a struct: as separate locals they hit the legacy pipeline's stack limit)
    function _expectPool(uint256 mid, uint8 role, address wantAsset, uint8 pool, uint256 amount) internal {
        PaySnap memory b = _paySnap(mid);
        (uint8 gotRole, address gotAsset, uint256 gotAmt) = _pay(mid, role, amount);
        assertEq(uint256(gotRole), uint256(role), "role in event");
        assertEq(gotAsset, wantAsset, "token in event");
        assertEq(gotAmt, amount, "amount in event");
        _afterPay(mid, b, wantAsset, pool, amount);
    }

    function _afterPay(uint256 mid, PaySnap memory b, address wantAsset, uint8 pool, uint256 amount) internal view {
        PaySnap memory a = _paySnap(mid);
        assertEq(a.buyAmt, b.buyAmt + (pool == 0 ? amount : 0), "option pool advance");
        assertEq(a.bond, b.bond + (pool == 1 ? amount : 0), "bond pool advance");
        assertEq(a.unrigPool, b.unrigPool + (pool == 2 ? amount : 0), "UNRIG pool advance");

        // Written as `a == b + amount`, not `a - b == amount`: a defect that routes a payment to the wrong side
        // leaves one side unchanged, and the subtraction form would panic first, hiding which assertion failed
        assertEq(a.sb, b.sb + (wantAsset == address(stable) ? amount : 0), "STABLE received");
        assertEq(a.wb, b.wb + (wantAsset == address(weth) ? amount : 0), "ETHLIKE received");
        assertEq(a.ub, b.ub + (wantAsset == address(unrig) ? amount : 0), "UNRIG received");
    }

    /// All nine roles one by one: the role and token in the event, the pool account actually advanced, and the
    /// token the recipient actually received are asserted together
    function test_payClaims_role_to_pool_and_currency() public {
        // Settle first so the UNRIG pool has something to pay (`m.unrigIn = o.mintVault`)
        (,,,, uint256 reserved0,,) = _mkt();
        SettleOrder memory o = _zero();
        o.mintVault = reserved0;
        markets.applySettlement(MID, o);

        // The four option pool roles (DAI market: token = STABLE)
        _expectPool(MID, 1, address(stable), 0, 11e18);
        _expectPool(MID, 2, address(stable), 0, 12e18);
        _expectPool(MID, 5, address(stable), 0, 13e18);
        _expectPool(MID, 6, address(stable), 0, 14e18);

        // The two bond pool roles (token always STABLE)
        _expectPool(MID, 3, address(stable), 1, 15e18);
        _expectPool(MID, 4, address(stable), 1, 16e18);

        // The three UNRIG pool roles
        _expectPool(MID, 7, address(unrig), 2, 17e18);
        _expectPool(MID, 8, address(unrig), 2, 18e18);
        _expectPool(MID, 9, address(unrig), 2, 19e18);
    }

    /// Early Rewards are credited when $UNRIG is claimed: each $UNRIG payment books
    /// floor(amount × earlyIn / unrigIn), the batch total goes to one credit call; nothing is minted, only booked;
    /// the receipt's earlyTotal is the booked amount.
    function test_payClaims_credits_early_rewards() public {
        (,,,, uint256 reserved0,,) = _mkt();
        assertEq(
            reserved0 % 4,
            0,
            "precondition: reservation is a multiple of 4, so 6.25x has no remainder and expected values are literals"
        );
        SettleOrder memory o = _zero();
        o.mintVault = reserved0;
        markets.applySettlement(MID, o);
        // earlyIn = reserved0 × 6.25, unrigIn = reserved0 ⟹ each 1 $UNRIG claimed books 6.25 Early Rewards
        Debit[] memory ds = new Debit[](3);
        ds[0] = Debit(MID, 7, 17e18); // trader
        ds[1] = Debit(MID, 8, 2e18); // creator
        ds[2] = Debit(MID, 9, 1e18); // promoter
        uint256 u0 = unrig.balanceOf(BOB);
        uint256 supply0 = unrig.totalSupply();
        uint256 held0 = earlyR.heldOf(address(markets));
        Receipt memory rc = markets.payClaims(BOB, ds, PayOut(false, false));
        assertEq(rc.unrigTotal, 20e18, "$UNRIG paid as usual");
        assertEq(rc.earlyTotal, 125e18, unicode"Early Rewards = 20 × 6.25 = 125");
        assertEq(unrig.balanceOf(BOB) - u0, 20e18, "only the minted $UNRIG is received");
        assertEq(unrig.totalSupply(), supply0, "Early Rewards are only booked, not minted: totalSupply unchanged");
        (uint256 cr,, uint256 cl,) = earlyR.accountOf(BOB);
        assertEq(cr, 125e18, "125 booked under BOB");
        assertEq(cl, 0, "early stage not over: nothing unlocked");
        assertEq(held0 - earlyR.heldOf(address(markets)), 125e18, "the same amount deducted from Markets");
    }

    /// Non-$UNRIG payments alone do not touch Early Rewards: receipt earlyTotal = 0 and no credit call
    function test_payClaims_no_unrig_no_early_credit() public {
        (,,,, uint256 reserved0,,) = _mkt();
        SettleOrder memory o = _zero();
        o.mintVault = reserved0;
        markets.applySettlement(MID, o);
        Debit[] memory ds = new Debit[](1);
        ds[0] = Debit(MID, 1, 5e18);
        uint256 held0 = earlyR.heldOf(address(markets));
        Receipt memory rc = markets.payClaims(BOB, ds, PayOut(false, false));
        assertEq(rc.earlyTotal, 0, "no $UNRIG payment, no Early Rewards");
        assertEq(earlyR.heldOf(address(markets)), held0, "amount held under Markets unchanged");
    }

    /// Same again on the ETH-denominated market: the option pool roles now pay ETHLIKE, the two bond pool roles
    /// still pay STABLE
    function test_payClaims_currency_follows_market_asset_except_bond() public {
        assertEq(markets.marketView(MID_ETH).asset, address(weth), "precondition: this market is ETH-denominated");

        _expectPool(MID_ETH, 1, address(weth), 0, 0.5 ether);
        _expectPool(MID_ETH, 5, address(weth), 0, 0.25 ether);
        // The bond pool does not follow the market's asset
        _expectPool(MID_ETH, 3, address(stable), 1, 20e18);
        _expectPool(MID_ETH, 4, address(stable), 1, 21e18);
    }

    /// Role 0 and ≥ 10 always revert with `InvalidRole`
    function test_payClaims_invalid_roles() public {
        vm.expectRevert(abi.encodeWithSignature("InvalidRole(uint8)", uint8(0)));
        markets.payClaims(BOB, _one(MID, 0, 1e18), PayOut(false, false));
        vm.expectRevert(abi.encodeWithSignature("InvalidRole(uint8)", uint8(10)));
        markets.payClaims(BOB, _one(MID, 10, 1e18), PayOut(false, false));
        vm.expectRevert(abi.encodeWithSignature("InvalidRole(uint8)", uint8(255)));
        markets.payClaims(BOB, _one(MID, 255, 1e18), PayOut(false, false));
        // Positive control: role 1 is valid
        markets.payClaims(BOB, _one(MID, 1, 1e18), PayOut(false, false));
    }

    /// `amount == 0` is skipped: no event, no pool advance, no transfer; and this check comes before the role check
    function test_payClaims_zero_amount_is_skipped_before_role_check() public {
        uint256 buy0 = markets.marketView(MID).optionPoolPaid;
        uint256 sb0 = stable.balanceOf(BOB);
        vm.recordLogs();
        markets.payClaims(BOB, _one(MID, 0, 0), PayOut(false, false)); // invalid role + zero amount
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 n;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter == address(markets)) ++n;
        }
        assertEq(n, 0, "no event at all");
        assertEq(markets.marketView(MID).optionPoolPaid, buy0, "pool account unchanged");
        assertEq(stable.balanceOf(BOB), sb0, "no money moved");
    }

    /// Only CLAIMS can call it
    function test_payClaims_only_claims() public {
        vm.prank(BOB);
        vm.expectRevert(abi.encodeWithSignature("OnlyClaims()"));
        markets.payClaims(BOB, _one(MID, 1, 1e18), PayOut(false, false));
    }

    /// Each of the three pool guards: exceeding it reverts with `MarketPoolShort(mid, pool)`, reporting that
    /// pool's own index
    function test_payClaims_three_pool_guards() public {
        (uint256 tp,,, uint256 pp,,,) = _mkt();
        vm.expectRevert(abi.encodeWithSignature("MarketPoolShort(uint256,uint8)", MID, uint8(0)));
        markets.payClaims(BOB, _one(MID, 1, tp + pp + 1), PayOut(false, false));

        uint256 bondCap = _bondEntries() * BOND_CONST;
        vm.expectRevert(abi.encodeWithSignature("MarketPoolShort(uint256,uint8)", MID, uint8(1)));
        markets.payClaims(BOB, _one(MID, 3, bondCap + 1), PayOut(false, false));

        // UNRIG pool: before settlement `unrigIn` is 0, so not even 1 wei can be paid
        vm.expectRevert(abi.encodeWithSignature("MarketPoolShort(uint256,uint8)", MID, uint8(2)));
        markets.payClaims(BOB, _one(MID, 7, 1), PayOut(false, false));

        // After settlement it can be paid (positive control: the revert above is not "role 7 can never pay")
        (,,,, uint256 reserved0,,) = _mkt();
        SettleOrder memory o = _zero();
        o.mintVault = reserved0;
        markets.applySettlement(MID, o);
        markets.payClaims(BOB, _one(MID, 7, 1), PayOut(false, false));
        assertEq(markets.marketView(MID).unrigPaid, 1, "UNRIG pool advanced by 1");
    }

    /// `payClaims` is atomic across legs: if either leg fails, the other does not land either.
    ///
    /// Why a separate test: payment order is $UNRIG first, then principal / stablecoin. In `payClaims`,
    /// `PayoutLib.send(TOKEN, user, unrigSum)` runs before `PayoutLib.pay(CONVERTER, STABLE, ETHLIKE, ...)`.
    /// And `Settlement._owed` makes a single POSITION item produce both a stable leg and an unrig leg; in OPTION
    /// mode there is no "claim principal only" option. This test pins whether one failing leg takes the other
    /// down with it.
    ///
    /// Freezing STABLE makes the leg paid second fail; the test then checks that the $UNRIG leg sent first was
    /// reverted too.
    function test_payClaims_is_atomic_across_legs() public {
        (,,,, uint256 reserved0,,) = _mkt();
        SettleOrder memory o = _zero();
        o.mintVault = reserved0;
        markets.applySettlement(MID, o);

        Debit[] memory ds = new Debit[](2);
        ds[0] = Debit(MID, 7, 30e18); // UNRIG leg: sent first
        ds[1] = Debit(MID, 1, 10e18); // option pool leg: paid second

        uint256 ub0 = unrig.balanceOf(BOB);
        stable.setFrozen(BOB, true); // make the leg paid second fail

        vm.expectRevert(bytes("ERC20Mock: frozen"));
        markets.payClaims(BOB, ds, PayOut(false, false));

        assertEq(unrig.balanceOf(BOB), ub0, "the UNRIG leg sent first is reverted too");
        assertEq(markets.marketView(MID).unrigPaid, 0, "no trace left in the accounts");

        // Inline positive control: without it, the two assertions above would pass trivially if this order could
        // never pay UNRIG in the first place, and the test would check nothing. Unfrozen, the same order must
        // land both legs.
        stable.setFrozen(BOB, false);
        uint256 sb0 = stable.balanceOf(BOB);
        markets.payClaims(BOB, ds, PayOut(false, false));
        assertEq(unrig.balanceOf(BOB) - ub0, 30e18, "control: same order, not frozen, pays UNRIG");
        assertEq(stable.balanceOf(BOB) - sb0, 10e18, "control: the principal leg pays too");
    }

    /// One batch of several debits mixing pools and markets: each keeps its own account and the recipient gets
    /// everything in one call
    function test_payClaims_batch_across_pools_and_markets() public {
        (,,,, uint256 reserved0,,) = _mkt();
        SettleOrder memory o = _zero();
        o.mintVault = reserved0;
        markets.applySettlement(MID, o);

        Debit[] memory ds = new Debit[](4);
        ds[0] = Debit(MID, 1, 10e18); // option pool of the DAI market
        ds[1] = Debit(MID, 3, 20e18); // bond pool (STABLE)
        ds[2] = Debit(MID, 7, 30e18); // UNRIG pool
        ds[3] = Debit(MID_ETH, 1, 0.5 ether); // option pool of the ETH market

        uint256 sb0 = stable.balanceOf(BOB);
        uint256 wb0 = weth.balanceOf(BOB);
        uint256 ub0 = unrig.balanceOf(BOB);
        markets.payClaims(BOB, ds, PayOut(false, false));

        assertEq(stable.balanceOf(BOB) - sb0, 30e18, "the two STABLE debits paid together");
        assertEq(weth.balanceOf(BOB) - wb0, 0.5 ether, "the ETH debit paid separately");
        assertEq(unrig.balanceOf(BOB) - ub0, 30e18, "the UNRIG debit paid separately");
        assertEq(markets.marketView(MID).optionPoolPaid, 10e18, "buyAmt");
        assertEq(markets.marketView(MID).bondPaid, 20e18, "bond");
        assertEq(markets.marketView(MID).unrigPaid, 30e18, "unrig");
        assertEq(markets.marketView(MID_ETH).optionPoolPaid, 0.5 ether, "eth buyAmt");
    }

    // ───── Raw Markets fields ─────

    /// The fields this file uses, all from `marketView` (`optionPoolPaid` is `m.optionPoolPaid` as-is)
    /// and `settleInputs`
    function _mkt()
        internal
        view
        returns (
            uint256 totalPrincipal,
            uint256 optionPoolPaid,
            uint256 bondPaid,
            uint256 penaltyPool,
            uint256 reserved,
            uint256 penaltyReserved,
            bool applied
        )
    {
        MarketInfo memory v = markets.marketView(MID);
        return (v.totalPrincipal, v.optionPoolPaid, v.bondPaid, v.penaltyPool, v.reserved, v.penaltyReserved, v.applied);
    }

    function _bondEntries() internal view returns (uint256) {
        return markets.marketView(MID).bondEntries;
    }
}
