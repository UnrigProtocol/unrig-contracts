// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Fixture} from "../base/Fixture.sol";
import {MOracleStub, MOutcomeStub} from "../mocks/MarketsStubs.sol";
import {VotingStub, ConverterStub, SettlementHarness} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {Markets} from "../../src/Markets.sol";
import {Converter} from "../../src/Converter.sol";
import {Outcome} from "../../src/Outcome.sol";
import {Token} from "../../src/Token.sol";
import {EarlyRewards} from "../../src/EarlyRewards.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";
import {Windows} from "../../src/lib/Windows.sol";
import {PayIn, Record, Status, Mode, SettleInputs, SettleRecord} from "../../src/interfaces/UnrigTypes.sol";

/// Markets needs the promoter functions and Staking needs `nowTs` / `uAt`;
/// each of the two existing stubs has only one half, so this combines them. Each behavior is copied from those stubs.
contract ZeroWinnerAdmin {
    bool public blockedFlag;
    address public treasury = address(0x7A5E);
    address public team = address(0x7EA1);
    address public adapter;

    mapping(address => uint32) internal _pid;
    mapping(uint32 => address) internal _at;
    uint32 public promoterCount;

    function addPromoter(address a) external returns (uint32 id) {
        id = ++promoterCount;
        _pid[a] = id;
        _at[id] = a;
    }

    function umaAdapter() external view returns (address) {
        return adapter;
    }

    function promoterId(address a) external view returns (uint32) {
        return _pid[a];
    }

    function promoterAt(uint32 id) external view returns (address) {
        return _at[id];
    }
}

/// After a zero-winner market settles, Staking (the global ledger `StakeLedger` in the split layout) is credited
/// with that market's staking share, and the injection is recorded in the period of the settlement transaction.
///
/// This test runs the real Markets + real Settlement + real Staking end to end, with no stub for any of them:
///   `Settlement.settle` computes the zero-winner `o.stake` (40% of the protocol fee, `Settlement._computeZeroWinner`)
///   → `Markets.applySettlement` transfers it to Staking and calls `inject` right after, in the same call
///     (as commented there, no call between the transfer and `inject()`)
///   → Staking records an injection in the period containing `nowTs`.
///
/// Zero winners are simple to trigger: nobody ever bought the resolved option (`wPrincipal == 0` in
/// `Settlement._mode`). Here only options 0 and 1 of a four-option market are bought, and the result is option 2.
contract ZeroWinnerStakeShareTest is TestBase, Fixture {
    ZeroWinnerAdmin admin;
    MOracleStub oracle;
    MOutcomeStub outcomeS;
    VotingStub voting;
    ConverterStub sconv;
    Token unrig;
    Converter conv;
    Markets markets;
    SettlementHarness settlement;
    StakingOracleHarness stk;
    ERC20Mock rewardA1;

    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant TREASURY = address(0x7A5E);
    address constant FUND = address(0xEA41);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;
    uint40 START;
    uint40 END;

    uint8 constant N = 4;
    uint256 constant BUY = 1_000e18;
    uint256 constant MID = 1;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        deployFixture();

        admin = new ZeroWinnerAdmin();
        oracle = new MOracleStub();
        outcomeS = new MOutcomeStub();
        voting = new VotingStub();
        sconv = new ConverterStub();
        rewardA1 = new ERC20Mock("WETH-reward", "WETHR", 18);

        // These contracts hold each other's addresses as constants, so the addresses are computed first. From here
        // this contract deploys EarlyRewards (n) → unrig (n+1) → stk (n+2) → conv (n+3) → markets (n+4), so
        // Markets lands at nonce + 4; settlement follows markets.
        address predTok = computeCreateAddress(address(this), nonceHint() + 1);
        address predicted = computeCreateAddress(address(this), nonceHint() + 4);
        address er = address(new EarlyRewards(predTok));
        unrig = new Token(address(this), FUND, er, predicted);
        assertEq(address(unrig), predTok, "predicted token");

        // Staking's asset0 is the market's settlement asset (Markets pays the staking share in it)
        stk = new StakingOracleHarness(
            StakingCfg({
                voting: address(voting),
                token: address(unrig),
                asset0: address(stable),
                asset1: address(rewardA1),
                converter: address(0xC0f7),
                ledger: address(0),
                staking: address(0),
                u0: U0,
                minterIndex: 0
            })
        );
        conv = new Converter(address(usdc), address(stable), address(weth), address(psm), predicted, address(stk));
        address predictedSettlement = computeCreateAddress(address(this), nonceHint() + 1);
        markets = new Markets(
            address(admin),
            address(this), // FACTORY = this test contract
            predictedSettlement,
            address(0xC1A1), // CLAIMS (this test does not claim)
            address(outcomeS),
            address(unrig),
            address(oracle),
            address(stk), // STAKING = the real staking contract
            address(conv),
            address(stable),
            address(weth),
            true
        );
        assertEq(address(markets), predicted, "predicted markets");
        settlement = new SettlementHarness(address(markets), address(outcomeS), address(admin), address(sconv));
        assertEq(address(settlement), predictedSettlement, "predicted settlement");

        START = uint40(T0);
        END = uint40(T0 + 30 days);
        _prep(CREATOR);
        _prep(BOB);
        _prep(CAROL);
        _prep(address(this)); // this contract is FACTORY; registering a market pays the creation fee and bond

        _register();

        // only options 0 and 1 are bought; the result will be option 2 → wPrincipal == 0 → zero winners
        vm.warp(T0 + 1 hours);
        vm.prank(BOB);
        markets.buyIn(MID, 0, BUY, address(0), PayIn.STABLE);
        vm.warp(T0 + 2 hours);
        vm.prank(CAROL);
        markets.buyIn(MID, 1, BUY, address(0), PayIn.STABLE);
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
        r.n = N;
        r.textHash = keccak256("ts6");
        r.textLength = 1;
        r.chunks = new address[](0);
        mid = markets.registerMarket(r, PayIn.STABLE);
    }

    // ══════════════ Tests ══════════════

    /// Zero-winner settlement: the amount credited = the market's staking share, and the injection is recorded in the
    /// period of the settlement transaction
    function test_zero_winner_injects_stake_share_in_settlement_period() public {
        _finalizeAndResolve(2); // resolve to option 2, which nobody bought
        uint256 settleAt = block.timestamp;
        (uint128 inj0,) = stk.xFlow(0);
        uint256 bal0 = stable.balanceOf(address(stk));
        assertEq(uint256(inj0), 0, "precondition: not a single wei credited before settlement");

        settlement.settle(MID);

        // (1) the mode really is zero winners (otherwise this test exercises a different path)
        assertEq(uint256(_mode()), uint256(uint8(Mode.ZERO_WINNER)), "precondition: mode is ZERO_WINNER");
        uint256 stakeShare = _zeroWinnerStakeShare();
        assertEq(
            stakeShare,
            120e18,
            unicode"precondition: two 1,000 buys → total fund pool 2,000 → fee 15% = 300 → staking 40% = 120"
        );

        // (2) amount credited == the market's staking share, to the wei
        (uint128 inj1,) = stk.xFlow(0);
        assertEq(uint256(inj1), stakeShare, "amount credited == the market's staking share");
        assertEq(stable.balanceOf(address(stk)) - bal0, stakeShare, "the amount actually received is the same");

        // (3) the injection is recorded in the period of the settlement transaction
        uint32 nInj = _nInj(0);
        assertTrue(nInj > 0, "an injection was recorded");
        (uint24 key, uint104 s0,) = _entry(0, nInj);
        assertEq(uint256(key), Windows.per(settleAt, U0), "injection period == period of the settlement transaction");
        assertEq(uint256(s0), stakeShare, "this entry's amount is the staking share");
    }

    /// Positive control: on the same scaffold, resolving to an option that was bought takes the OPTION branch, not
    /// zero winners, and the staking share has a different formula (fee on the profit pool, not the total fund pool).
    /// Without this test, "mode is ZERO_WINNER" in the test above could hold by coincidence.
    function test_positive_control_option_mode_differs() public {
        _finalizeAndResolve(0); // option 0 was bought → OPTION
        settlement.settle(MID);

        assertEq(uint256(_mode()), uint256(uint8(Mode.OPTION)), "this test takes the OPTION branch");

        // In OPTION the protocol fee is taken on the profit pool (WP Ch.2), not the total fund pool, so the number
        // differs: profit = gross − wPrincipal = 2,000 − 1,000 = 1,000; fee = 15% = 150; staking 40% = 60
        (uint128 inj1,) = stk.xFlow(0);
        assertEq(uint256(inj1), 60e18, "the OPTION branch has a different staking share");
        assertTrue(uint256(inj1) != 120e18, "differs from the zero-winner branch, so the test above is no coincidence");
    }

    /// Advancing right after settlement still balances (the period `inject` lands in decides where release starts)
    function test_injected_amount_releases_from_that_period() public {
        _finalizeAndResolve(2);
        uint256 settleAt = block.timestamp;
        settlement.settle(MID);
        (uint128 injected,) = stk.xFlow(0);

        // within the same period this entry has not started releasing
        // (release starts from the next period: `key ≤ pAct − 1`)
        assertEq(stk.xRel(0), 0, "nothing released in the settlement period");

        // after one full release period: all released, and no more than was credited
        vm.warp(Windows.bnd(Windows.per(settleAt, U0) + 1 + M + 1, U0));
        stk.advance(type(uint32).max);
        assertEq(stk.xRel(0), uint256(injected), "all released after one release period, to the wei");
    }

    // ───── Reading Settlement's record and Markets' raw slots ─────

    /// Before settlement, every option that was bought must go through its wrap-up step once;
    /// otherwise `settleInputs.finalizedReady` is false and `settle` refuses
    function _finalizeAndResolve(uint8 winner) internal {
        vm.warp(uint256(END) + 1);
        markets.finalizeOption(MID, 0);
        markets.finalizeOption(MID, 1);
        vm.warp(uint256(END) + Windows.B168);
        outcomeS.set(MID, uint8(Status.LOCKED), winner, 3, uint40(block.timestamp));
    }

    function _mode() internal view returns (uint8) {
        (SettleRecord memory r,,) = settlement.record(MID);
        return r.mode;
    }

    /// The expected value does not come from the implementation: for zero winners
    /// `fee = gross·15%`, `o.stake = fee·40%`, `gross = totalPrincipal + penaltyPool`
    /// (WP Ch.4, "5. Special Cases"). Inputs are read from the market; the formula is written out here.
    function _zeroWinnerStakeShare() internal view returns (uint256) {
        SettleInputs memory In = markets.settleInputs(MID, 2);
        uint256 gross = uint256(In.totalPrincipal) + In.penaltyPool;
        return ((gross * 15) / 100) * 40 / 100;
    }

    function _nInj(uint256 a) internal view returns (uint32 n) {
        (bool ok, bytes memory ret) = address(stk).staticcall(abi.encodeWithSignature("assetRaw(uint256)", a));
        assertTrue(ok, "assetRaw");
        assembly { n := mload(add(ret, 0xc0)) }
    }

    function _entry(uint256 a, uint32 n) internal view returns (uint24 key, uint104 s0, uint128 s1) {
        (bool ok, bytes memory ret) =
            address(stk).staticcall(abi.encodeWithSignature("entryRaw(uint256,bool,uint32)", a, false, n));
        assertTrue(ok, "entryRaw");
        return abi.decode(ret, (uint24, uint104, uint128));
    }
}
