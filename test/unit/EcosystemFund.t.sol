// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Token} from "../../src/Token.sol";
import {EcosystemFund} from "../../src/EcosystemFund.sol";
import {PayOut, CommitItem} from "../../src/interfaces/UnrigTypes.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";

/// Staking pool stand-in: stake does `transferFrom(msg.sender, this, amount)` like the real contract, unstake returns
/// the same amount, and claimReward pays a fixed dividend to the caller. It only checks the fund's own books
/// (release, spending, forwarding); the full path with real staking and voting runs in `EcosystemFundLive.t`
/// (real deployment).
contract FundStakingStub {
    Token public immutable tok;
    ERC20Mock public immutable div;
    mapping(address => uint256) public stakeOf;
    uint32 public lastMaxClassify;

    constructor(Token t_, ERC20Mock d_) {
        tok = t_;
        div = d_;
    }

    function stake(uint96 amount, uint32 maxClassify) external {
        lastMaxClassify = maxClassify;
        stakeOf[msg.sender] += amount;
        tok.transferFrom(msg.sender, address(this), amount);
    }

    function unstake(uint96 amount, uint32) external {
        stakeOf[msg.sender] -= amount;
        tok.transfer(msg.sender, amount);
    }

    function claimReward(PayOut calldata, uint32) external {
        div.mint(msg.sender, 3e18);
    }
}

/// Voting stand-in: records only the caller and calldata of the last call
contract FundVotingStub {
    address public lastCaller;
    bytes public lastCall;

    function commit(uint256, bytes32, uint96, uint32) external {
        lastCaller = msg.sender;
        lastCall = msg.data;
    }

    function commitMany(CommitItem[] calldata) external {
        lastCaller = msg.sender;
        lastCall = msg.data;
    }

    function withdrawCommit(uint256) external {
        lastCaller = msg.sender;
        lastCall = msg.data;
    }

    function reveal(uint256, uint8, bytes32) external {
        lastCaller = msg.sender;
        lastCall = msg.data;
    }
}

/// Ecosystem Fund (WP Ch.6, "Ecosystem Fund").
/// Expected values worked out by hand: 2.5B in 25 tranches of 100M; tranche 1 is released at deployment, then
/// another 100M every full 30 days. Only released tokens can be staked, voted with or withdrawn
/// (staked + withdrawn ≤ released). The operator is a dedicated multisig, fixed at deployment.
contract EcosystemFundTest is TestBase {
    Token t;
    EcosystemFund f;
    FundStakingStub stk;
    FundVotingStub vot;
    ERC20Mock div;

    address constant OP = address(0x0BE7);
    address constant OUT = address(0x0077);
    address constant STRANGER = address(0x5AAA);
    address constant EARLY_R = address(0xEA71);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant M = 30 days;
    uint256 constant E8 = 100_000_000e18; // 100M

    function setUp() public {
        vm.warp(T0);
        div = new ERC20Mock("DAI", "DAI", 18);
        // Order: stk(n) needs the Token address; Token(n+1) needs the fund address; vot(n+2); fund(n+3)
        uint256 n = vm.getNonce(address(this));
        address predTok = _create(address(this), n + 1);
        address predFund = _create(address(this), n + 3);
        stk = new FundStakingStub(Token(predTok), div);
        t = new Token(address(this), predFund, EARLY_R, address(0x6E00));
        vot = new FundVotingStub();
        f = new EcosystemFund(address(t), OP, address(stk), address(vot));
        assertEq(address(f), predFund, "predicted fund");
    }

    function _create(address d, uint256 n) internal pure returns (address) {
        bytes memory rlp;
        if (n <= 0x7f) rlp = abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n));
        else rlp = abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(rlp))));
    }

    // ══════════════ Deployment and constants ══════════════

    function test_deploy_state() public view {
        assertEq(t.balanceOf(address(f)), 2_500_000_000e18, "2.5B in the fund account");
        assertEq(f.TOTAL(), 2_500_000_000e18, "TOTAL");
        assertEq(f.MONTHLY(), 100_000_000e18, "MONTHLY");
        assertEq(f.MONTHS(), 25, "MONTHS");
        assertEq(f.MONTH(), 30 days, "MONTH");
        assertEq(uint256(f.START()), T0, "counted from deployment");
        assertEq(f.OPERATOR(), OP, "operator");
        assertEq(f.TOKEN(), address(t), "token");
        assertEq(f.STAKING(), address(stk), "staking");
        assertEq(f.VOTING(), address(vot), "voting");
    }

    /// Constructor: reverts if any of the four addresses is 0
    function test_ctor_zero_address() public {
        vm.expectRevert(abi.encodeWithSignature("ZeroAddress()"));
        new EcosystemFund(address(0), OP, address(stk), address(vot));
        vm.expectRevert(abi.encodeWithSignature("ZeroAddress()"));
        new EcosystemFund(address(t), address(0), address(stk), address(vot));
        vm.expectRevert(abi.encodeWithSignature("ZeroAddress()"));
        new EcosystemFund(address(t), OP, address(0), address(vot));
        vm.expectRevert(abi.encodeWithSignature("ZeroAddress()"));
        new EcosystemFund(address(t), OP, address(stk), address(0));
    }

    // ══════════════ Release ══════════════

    /// Periods 0, 1, 24, 25, 26: 100M at deployment; +100M every full 30 days; capped at 2.5B from tranche 25
    /// (after 24 × 30 days)
    function test_release_schedule() public {
        assertEq(f.released(), 1 * E8, "tranche 1 is released at deployment");
        vm.warp(T0 + M - 1);
        assertEq(f.released(), 1 * E8, "1 second short of 30 days: still 100M");
        vm.warp(T0 + M);
        assertEq(f.released(), 2 * E8, "30 days: 200M");
        vm.warp(T0 + 23 * M);
        assertEq(f.released(), 24 * E8, "after 23 months: 2.4B");
        vm.warp(T0 + 24 * M);
        assertEq(f.released(), 25 * E8, "after 24 months: tranche 25, 2.5B");
        vm.warp(T0 + 25 * M);
        assertEq(f.released(), 25 * E8, "no further increase after that");
        vm.warp(T0 + 100 * M);
        assertEq(f.released(), 2_500_000_000e18, "never more than 2.5B");
    }

    // ══════════════ Only released tokens can be spent ══════════════

    function test_withdraw_up_to_released() public {
        vm.startPrank(OP);
        f.withdraw(OUT, 60_000_000e18);
        vm.expectRevert(abi.encodeWithSignature("ExceedsReleased(uint256,uint256)", 40_000_000e18 + 1, 40_000_000e18));
        f.withdraw(OUT, 40_000_000e18 + 1);
        f.withdraw(OUT, 40_000_000e18); // uses up exactly tranche 1
        vm.stopPrank();
        assertEq(t.balanceOf(OUT), E8, "100M withdrawn");
        assertEq(f.available(), 0, "tranche 1 used up");
        vm.warp(T0 + M);
        assertEq(f.available(), E8, "tranche 2 has arrived");
    }

    /// Only released tokens can be staked; staking counts against the same budget, so withdrawn + staked ≤ released
    function test_stake_only_released_and_shares_budget_with_withdraw() public {
        vm.startPrank(OP);
        vm.expectRevert(abi.encodeWithSignature("ExceedsReleased(uint256,uint256)", E8 + 1, E8));
        f.stake(uint96(E8 + 1), 5);
        f.stake(uint96(70_000_000e18), 5);
        assertEq(stk.stakeOf(address(f)), 70_000_000e18, "really transferred into the staking pool");
        assertEq(stk.lastMaxClassify(), 5, "argument forwarded unchanged");
        assertEq(f.staked(), 70_000_000e18, "staked");
        vm.expectRevert(abi.encodeWithSignature("ExceedsReleased(uint256,uint256)", 30_000_000e18 + 1, 30_000_000e18));
        f.withdraw(OUT, 30_000_000e18 + 1);
        f.unstake(uint96(20_000_000e18), 5);
        assertEq(f.staked(), 50_000_000e18, "unstaking frees up budget");
        f.withdraw(OUT, 50_000_000e18); // released 100M = staked 50M + withdrawn 50M
        vm.stopPrank();
        assertEq(f.available(), 0, "available 0");
        assertEq(
            t.balanceOf(address(f)), 2_500_000_000e18 - 100_000_000e18, unicode"balance = 2.5B − staked − withdrawn"
        );
    }

    /// Only the operator can act: withdraw, stake, unstake, claim dividends, the four voting entry points, sweep
    function test_operator_only() public {
        bytes memory no = abi.encodeWithSignature("NotOperator()");
        vm.startPrank(STRANGER);
        vm.expectRevert(no);
        f.withdraw(OUT, 1);
        vm.expectRevert(no);
        f.stake(1, 0);
        vm.expectRevert(no);
        f.unstake(1, 0);
        vm.expectRevert(no);
        f.claimReward(PayOut(false, false), 0);
        vm.expectRevert(no);
        f.commit(1, bytes32(0), 1, 0);
        vm.expectRevert(no);
        f.commitMany(new CommitItem[](0));
        vm.expectRevert(no);
        f.withdrawCommit(1);
        vm.expectRevert(no);
        f.reveal(1, 0, bytes32(0));
        vm.expectRevert(no);
        f.sweep(address(div), OUT, 1);
        vm.stopPrank();
    }

    /// The four voting entry points are forwarded unchanged to VOTING with the fund as caller (the voting allowance
    /// comes from the fund's stake)
    function test_voting_calls_are_forwarded_from_the_fund() public {
        vm.startPrank(OP);
        f.commit(7, bytes32(uint256(1)), 9, 3);
        assertEq(vot.lastCaller(), address(f), "the voter is the fund itself");
        assertEq(
            keccak256(vot.lastCall()),
            keccak256(
                abi.encodeWithSignature(
                    "commit(uint256,bytes32,uint96,uint32)", 7, bytes32(uint256(1)), uint96(9), uint32(3)
                )
            ),
            "commit args"
        );
        f.reveal(7, 2, bytes32(uint256(5)));
        assertEq(
            keccak256(vot.lastCall()),
            keccak256(abi.encodeWithSignature("reveal(uint256,uint8,bytes32)", 7, uint8(2), bytes32(uint256(5)))),
            "reveal args"
        );
        f.withdrawCommit(7);
        assertEq(
            keccak256(vot.lastCall()),
            keccak256(abi.encodeWithSignature("withdrawCommit(uint256)", 7)),
            "withdrawCommit args"
        );
        vm.stopPrank();
    }

    /// Staking dividends go into the fund account and the operator takes them out. The fund's own $UNRIG cannot leave
    /// through sweep, only through withdraw (bounded by the released amount); sweep can move only the surplus, which
    /// is 0 here.
    function test_dividends_stay_in_fund_and_sweep() public {
        vm.startPrank(OP);
        f.claimReward(PayOut(false, false), 0);
        assertEq(div.balanceOf(address(f)), 3e18, "dividends went into the fund account");
        f.sweep(address(div), OUT, 3e18);
        assertEq(div.balanceOf(OUT), 3e18, "operator took them out");
        vm.expectRevert(abi.encodeWithSignature("ExceedsSurplus(uint256,uint256)", 1, 0));
        f.sweep(address(t), OUT, 1);
        vm.stopPrank();
        vm.deal(address(f), 2 ether);
        vm.prank(OP);
        f.sweep(address(0), OUT, 2 ether);
        assertEq(OUT.balance, 2 ether, "native ETH dividends can be taken out too");
    }

    // ══════════════ $UNRIG sent back or sent to the fund by mistake ══════════════
    // surplus = balance − (2.5B − withdrawn − staked); it leaves only through sweep, does not change `used` and does
    // not raise available().

    function _sendBack(uint256 a) internal {
        vm.prank(OUT);
        t.transfer(address(f), a);
    }

    /// With nothing sent back, sweep cannot take a single wei: checked with tokens unreleased, released but unused,
    /// and staked, both before and after all 25 tranches are released
    function test_surplus_never_reaches_the_funds_own_unrig() public {
        bytes memory e = abi.encodeWithSignature("ExceedsSurplus(uint256,uint256)", 1, 0);
        vm.startPrank(OP);
        assertEq(f.surplus(), 0, "surplus is 0 at deployment");
        vm.expectRevert(e);
        f.sweep(address(t), OUT, 1); // 2.4B unreleased + 100M released but unused are all in the fund
        f.stake(uint96(60_000_000e18), 0);
        f.withdraw(OUT, 40_000_000e18);
        assertEq(f.surplus(), 0, "still 0 after staking and withdrawing");
        vm.expectRevert(e);
        f.sweep(address(t), OUT, 1);
        vm.warp(T0 + 30 * M);
        assertEq(f.surplus(), 0, "still 0 after all 25 tranches are released");
        vm.expectRevert(e);
        f.sweep(address(t), OUT, 1);
        f.unstake(uint96(60_000_000e18), 0);
        vm.expectRevert(e);
        f.sweep(address(t), OUT, 1);
        vm.stopPrank();
    }

    /// Send back X: surplus is exactly X and so is the sweep limit; the stake and withdraw limits are unchanged;
    /// sweep does not change withdrawn or staked
    function test_surplus_is_exactly_what_was_sent_back() public {
        vm.startPrank(OP);
        f.withdraw(OUT, 30_000_000e18);
        f.stake(uint96(50_000_000e18), 0);
        vm.stopPrank();
        uint256 av = f.available();
        assertEq(av, 20_000_000e18, "precondition: 20M available");
        _sendBack(7_000_000e18);
        assertEq(f.surplus(), 7_000_000e18, "surplus = the 7M sent back");
        assertEq(f.available(), av, "tokens sent back do not raise available()");
        vm.startPrank(OP);
        // Backdoor check: tokens sent back cannot be staked or withdrawn
        vm.expectRevert(abi.encodeWithSignature("ExceedsReleased(uint256,uint256)", av + 1, av));
        f.stake(uint96(av + 1), 0);
        vm.expectRevert(abi.encodeWithSignature("ExceedsReleased(uint256,uint256)", av + 1, av));
        f.withdraw(OUT, av + 1);
        vm.expectRevert(abi.encodeWithSignature("ExceedsSurplus(uint256,uint256)", 7_000_000e18 + 1, 7_000_000e18));
        f.sweep(address(t), OUT, 7_000_000e18 + 1);
        f.sweep(address(t), OUT, 3_000_000e18);
        assertEq(f.surplus(), 4_000_000e18, "after a partial sweep the rest is still surplus");
        f.sweep(address(t), OUT, 4_000_000e18);
        vm.stopPrank();
        assertEq(f.surplus(), 0, "all swept");
        assertEq(f.withdrawn(), 30_000_000e18, "withdrawn not changed by sweep");
        assertEq(f.staked(), 50_000_000e18, "staked not changed by sweep");
        assertEq(f.available(), av, "available() unchanged");
        assertEq(
            t.balanceOf(address(f)),
            2_500_000_000e18 - 30_000_000e18 - 50_000_000e18,
            unicode"balance = 2.5B − withdrawn − staked"
        );
        // Unstake: the tokens return to the fund and surplus stays 0 (they are the fund's own)
        vm.prank(OP);
        f.unstake(uint96(50_000_000e18), 0);
        assertEq(f.surplus(), 0, "unstaking does not create surplus");
    }

    /// Withdraw X, get it sent back, then sweep it: the net outflow is still X, with no extra budget
    function test_withdraw_then_return_then_sweep_nets_out() public {
        vm.prank(OP);
        f.withdraw(OUT, E8);
        _sendBack(E8);
        assertEq(f.available(), 0, "tranche 1 already used up; sending back does not restore it");
        vm.prank(OP);
        f.sweep(address(t), OUT, E8);
        assertEq(t.balanceOf(OUT), E8, "the recipient still holds 100M");
        assertEq(t.balanceOf(address(f)), 2_500_000_000e18 - E8, "net outflow from the fund is 100M");
        assertEq(f.withdrawn(), E8, "withdrawn");
    }

    /// sweep(TOKEN): reverts for a non-operator; reverts for to = 0
    function test_sweep_token_guards() public {
        vm.prank(OP);
        f.withdraw(OUT, 10e18);
        _sendBack(10e18);
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSignature("NotOperator()"));
        f.sweep(address(t), STRANGER, 1);
        vm.prank(OP);
        vm.expectRevert(abi.encodeWithSignature("ZeroAddress()"));
        f.sweep(address(t), address(0), 1);
        assertEq(f.surplus(), 10e18, "nothing taken");
    }
}
