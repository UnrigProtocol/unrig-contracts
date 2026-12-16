// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, MarketsStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {Outcome} from "../../src/Outcome.sol";
import {Token} from "../../src/Token.sol";
import {Staking} from "../../src/Staking.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakeLedger} from "../../src/split/StakeLedger.sol";
import {StakeFund} from "../../src/split/StakeFund.sol";
import {StakeVote} from "../../src/split/StakeVote.sol";
import {Windows} from "../../src/lib/Windows.sol";
import {PayOut} from "../../src/interfaces/UnrigTypes.sol";

/// Gas of the three-contract split layout, measured side by side with the single-contract layout.
/// Both sides run exactly the same timeline and actions, so the difference is the cost of the extra cross-contract
/// calls the split adds.
///
/// Same conventions as the other gas suites: all scaffolding is in setUp, and the measured call is the first touch
/// in this test function's transaction.
/// Levels measured: 0 keys and several keys, plus the keyTail / nCkpt dimensions further down.
contract SplitStakingGasTest is TestBase {
    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;

    address constant CREATOR = address(0xC0);
    address constant U = address(0xA100);
    bytes32 constant SALT = keccak256("g");

    AdminStub adminA;
    MarketsStub marketsA;
    Token tokA;
    ERC20Mock a0A;
    ERC20Mock a1A;
    Staking one;
    Outcome outA;
    SovereignVoting votingA;

    AdminStub adminB;
    MarketsStub marketsB;
    Token tokB;
    ERC20Mock a0B;
    ERC20Mock a1B;
    StakeLedger ledger;
    StakeFund fund;
    StakeVote vote;
    Outcome outB;
    SovereignVoting votingB;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        _deployOne();
        _deployThree();
        tokA.transfer(U, 2_000_000e18);
        tokB.transfer(U, 2_000_000e18);
        vm.startPrank(U);
        tokA.approve(address(one), type(uint256).max);
        tokB.approve(address(fund), type(uint256).max);
        one.stake(1_000_000e18, 0);
        fund.stake(1_000_000e18, 0);
        vm.stopPrank();

        vm.warp(T0 + 80 hours);
        _inject(3_000e18);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);
    }

    function _addr(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _cfg(address voting_, address token_, address as0, address as1, address ledger_, address staking_)
        internal
        view
        returns (StakingCfg memory c)
    {
        c = StakingCfg({
            voting: voting_,
            token: token_,
            asset0: as0,
            asset1: as1,
            converter: address(0xC0f7),
            ledger: ledger_,
            staking: staking_,
            u0: U0,
            minterIndex: 0
        });
    }

    function _deployOne() internal {
        adminA = new AdminStub();
        marketsA = new MarketsStub();
        tokA = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0A = new ERC20Mock("DAI", "DAI", 18);
        a1A = new ERC20Mock("WETH", "WETH", 18);
        address pVoting = _addr(address(this), vm.getNonce(address(this)) + 2);
        StakingCfg memory c = _cfg(pVoting, address(tokA), address(a0A), address(a1A), address(0), address(0));
        one = new Staking(c);
        outA = new Outcome(address(marketsA), address(adminA), pVoting);
        votingA = new SovereignVoting(address(one), address(outA), U0);
    }

    function _deployThree() internal {
        adminB = new AdminStub();
        marketsB = new MarketsStub();
        tokB = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0B = new ERC20Mock("DAI", "DAI", 18);
        a1B = new ERC20Mock("WETH", "WETH", 18);
        uint64 n = vm.getNonce(address(this));
        address pFund = _addr(address(this), n + 1);
        address pVote = _addr(address(this), n + 2);
        address pVoting = _addr(address(this), n + 4);

        StakingCfg memory cl = _cfg(pVoting, address(tokB), address(a0B), address(a1B), address(0), pFund);
        ledger = new StakeLedger(cl);
        StakingCfg memory cf = _cfg(pVoting, address(tokB), address(a0B), address(a1B), address(ledger), pFund);
        fund = new StakeFund(cf, pVote);
        vote = new StakeVote(pVoting, address(fund), address(tokB), U0, 0);
        outB = new Outcome(address(marketsB), address(adminB), pVoting);
        votingB = new SovereignVoting(address(vote), address(outB), U0);
    }

    function _inject(uint256 amt) internal {
        a0A.mint(address(one), amt);
        one.inject(address(a0A));
        a0B.mint(address(ledger), amt);
        ledger.inject(address(a0B));
    }

    function _openMarket(uint256 mid, uint256 nowTs) internal {
        marketsA.setBrief(mid, CREATOR, uint40(nowTs - 121 hours), 3, uint40(nowTs - 200 hours));
        marketsB.setBrief(mid, CREATOR, uint40(nowTs - 121 hours), 3, uint40(nowTs - 200 hours));
    }

    function _h(address c, uint256 mid, uint8 opt) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, c, mid, U, opt, SALT));
    }

    /// Builds up n active keys (on both sides) for the "several keys" level
    function _buildKeys(uint256 n) internal {
        for (uint256 d = 0; d < n; ++d) {
            uint256 nowTs = T0 + 80 hours + d * DELTA;
            vm.warp(nowTs);
            one.advance(type(uint32).max);
            fund.advance(type(uint32).max);
            uint256 mid = d + 1;
            _openMarket(mid, nowTs);
            uint256 q = _quotaOne(mid);
            if (q == 0) continue;
            vm.prank(U);
            votingA.commit(mid, _h(address(votingA), mid, 1), uint96(q), 0);
            vm.prank(U);
            votingB.commit(mid, _h(address(votingB), mid, 1), uint96(q), 0);
        }
    }

    function _quotaOne(uint256 mid) internal returns (uint256 q) {
        (,,, uint40 st) = marketsA.brief(mid);
        (bool ok, bytes memory ret) = address(one)
            .call(abi.encodeWithSignature("previewQuota(address,uint256,uint40,uint32)", U, mid, st, uint32(0)));
        assertFalse(ok, "reverts");
        if (ret.length < 36) return 0;
        assembly { q := mload(add(ret, 0x24)) }
    }

    // ══════════════ Side by side, call by call ══════════════

    function test_gas_split_stake() public {
        vm.prank(U);
        uint256 g = gasBefore();
        one.stake(1e18, 0);
        uint256 ua = gasAfter(g);

        vm.prank(U);
        g = gasBefore();
        fund.stake(1e18, 0);
        uint256 ub = gasAfter(g);

        reportGas("stake single-contract (0 keys)", ua, 0);
        reportGas("stake split (0 keys)", ub, 0);
        log("  increase (bp)", int256((int256(ub) - int256(ua)) * 10000 / int256(ua)));
    }

    function test_gas_split_unstake() public {
        vm.prank(U);
        uint256 g = gasBefore();
        one.unstake(1e18, 0);
        uint256 ua = gasAfter(g);

        vm.prank(U);
        g = gasBefore();
        fund.unstake(1e18, 0);
        uint256 ub = gasAfter(g);
        reportGas("unstake single-contract (0 keys)", ua, 0);
        reportGas("unstake split (0 keys)", ub, 0);
        log("  increase (bp)", int256((int256(ub) - int256(ua)) * 10000 / int256(ua)));
    }

    /// commit pays the most for the split: SovereignVoting → vote ledger → fund ledger, with an extsloadMany
    /// in between
    function test_gas_split_commit_first() public {
        uint256 nowTs = T0 + 80 hours;
        vm.warp(nowTs);
        _openMarket(1, nowTs);
        uint256 q = _quotaOne(1);
        assertTrue(q > 0, "allowance");

        vm.prank(U);
        uint256 g = gasBefore();
        votingA.commit(1, _h(address(votingA), 1, 1), uint96(q), 0);
        uint256 ua = gasAfter(g);

        vm.prank(U);
        g = gasBefore();
        votingB.commit(1, _h(address(votingB), 1, 1), uint96(q), 0);
        uint256 ub = gasAfter(g);

        reportGas("commit first on market single-contract (0 keys)", ua, 0);
        reportGas("commit first on market split (0 keys)", ub, 0);
        log("  increase (bp)", int256((int256(ub) - int256(ua)) * 10000 / int256(ua)));
    }

    /// commit after building up 8 active keys: the range `extsloadMany` has to fetch gets longer, so this level
    /// shows the real cost
    function test_gas_split_commit_with_keys() public {
        _buildKeys(8);
        uint256 nowTs = T0 + 80 hours + 8 * DELTA;
        vm.warp(nowTs);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);
        _openMarket(9, nowTs);
        uint256 q = _quotaOne(9);
        if (q == 0) {
            log("[gas] allowance used up at 8 keys; test skipped");
            return;
        }

        vm.prank(U);
        uint256 g = gasBefore();
        votingA.commit(9, _h(address(votingA), 9, 1), uint96(q), 0);
        uint256 ua = gasAfter(g);

        vm.prank(U);
        g = gasBefore();
        votingB.commit(9, _h(address(votingB), 9, 1), uint96(q), 0);
        uint256 ub = gasAfter(g);

        reportGas("commit single-contract (8 active keys)", ua, 0);
        reportGas("commit split (8 active keys)", ub, 0);
        log("  increase (bp)", int256((int256(ub) - int256(ua)) * 10000 / int256(ua)));
    }

    /// stake with keys: every `_settle` round crosses contracts through `_b1Sync` / `_b2AAtMany`
    function test_gas_split_stake_with_keys() public {
        _buildKeys(8);
        uint256 nowTs = T0 + 80 hours + 9 * DELTA;
        vm.warp(nowTs);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);

        vm.prank(U);
        uint256 g = gasBefore();
        one.stake(1e18, type(uint32).max);
        uint256 ua = gasAfter(g);

        vm.prank(U);
        g = gasBefore();
        fund.stake(1e18, type(uint32).max);
        uint256 ub = gasAfter(g);

        reportGas("stake single-contract (8 active keys)", ua, 0);
        reportGas("stake split (8 active keys)", ub, 0);
        log("  increase (bp)", int256((int256(ub) - int256(ua)) * 10000 / int256(ua)));
    }

    function test_gas_split_claim() public {
        vm.warp(T0 + 80 hours + 12 * DELTA);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);

        vm.prank(U);
        uint256 g = gasBefore();
        one.claimReward(PayOut(false, false), 0);
        uint256 ua = gasAfter(g);

        vm.prank(U);
        g = gasBefore();
        fund.claimReward(PayOut(false, false), 0);
        uint256 ub = gasAfter(g);
        reportGas("claimReward single-contract", ua, 0);
        reportGas("claimReward split", ub, 0);
        log("  increase (bp)", int256((int256(ub) - int256(ua)) * 10000 / int256(ua)));
    }

    // ══════════════ By level: the keyTail and nCkpt dimensions ══════════════
    //
    // `_buildKeys(8)` keeps all 8 keys inside the M=30 window, so the single-contract `_scanStart` also returns 0
    // and both layouts read the same number of slots. The linear term for "the vote ledger reads the voter's own
    // history" is therefore always zero at that level, and the difference there is all fixed overhead. With the
    // split, the number of active keys is no longer the only parameter: `keyTail` (T) and `nCkpt` are two more.

    /// One 1-wei stake per day, pushing `nCkpt` up to n; the allowance is unaffected (a larger stake only widens it)
    function _buildCkpts(uint256 n) internal {
        for (uint256 d = 1; d <= n; ++d) {
            vm.warp(T0 + 80 hours + d * DELTA);
            one.advance(type(uint32).max);
            fund.advance(type(uint32).max);
            vm.prank(U);
            one.stake(1, type(uint32).max);
            vm.prank(U);
            fund.stake(1, type(uint32).max);
        }
    }

    function _commitAt(uint256 mid, uint256 nowTs) internal returns (uint256 ua, uint256 ub) {
        vm.warp(nowTs);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);
        _openMarket(mid, nowTs);
        uint256 q = _quotaOne(mid);
        assertTrue(q > 0, "allowance");
        vm.prank(U);
        uint256 g = gasBefore();
        votingA.commit(mid, _h(address(votingA), mid, 1), uint96(q), 0);
        ua = gasAfter(g);
        vm.prank(U);
        g = gasBefore();
        votingB.commit(mid, _h(address(votingB), mid, 1), uint96(q), 0);
        ub = gasAfter(g);
    }

    /// Dimension 1: `nCkpt`. 0 keys; 150 more checkpoints are added (nCkpt=1 → nCkpt=151)
    function test_gas_dim_nCkpt() public {
        (uint256 a0_, uint256 b0) = _commitAt(1, T0 + 80 hours);
        reportGas("commit single-contract (nCkpt=1)", a0_, 0);
        reportGas("commit split (nCkpt=1)", b0, 0);

        _buildCkpts(150);
        (uint256 a1_, uint256 b1) = _commitAt(2, T0 + 80 hours + 152 * DELTA);
        reportGas("commit single-contract (nCkpt=151)", a1_, 0);
        reportGas("commit split (nCkpt=151)", b1, 0);
        log("  single-contract increase (bp)", int256((int256(a1_) - int256(a0_)) * 10000 / int256(a0_)));
        log("  split increase (bp)", int256((int256(b1) - int256(b0)) * 10000 / int256(b0)));
        log("  split vs single-contract (bp)", int256((int256(b1) - int256(a1_)) * 10000 / int256(a1_)));
    }

    /// Dimension 2: `keyTail` is large but there are no active keys: a dormant voter comes back for a first vote.
    function test_gas_dim_dormant_voter() public {
        _buildKeys(6);
        uint256 t = T0 + 80 hours + 6 * DELTA;
        // Long sleep: every key expires and rolls out of the window (more than M + 2 periods)
        vm.warp(t + 40 * DELTA);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);

        (uint256 ua, uint256 ub) = _commitAt(100, t + 41 * DELTA);
        reportGas("commit single-contract (keyTail=6, 0 active)", ua, 0);
        reportGas("commit split (keyTail=6, 0 active)", ub, 0);
        log("  split vs single-contract (bp)", int256((int256(ub) - int256(ua)) * 10000 / int256(ua)));
    }

    /// Dimension 3: both at once, the "daily voter" level
    function test_gas_dim_both() public {
        // One vote and one checkpoint per day, 24 days in a row
        for (uint256 d = 0; d < 24; ++d) {
            uint256 nowTs = T0 + 80 hours + d * DELTA;
            vm.warp(nowTs);
            one.advance(type(uint32).max);
            fund.advance(type(uint32).max);
            vm.prank(U);
            one.stake(1e18, type(uint32).max);
            vm.prank(U);
            fund.stake(1e18, type(uint32).max);
            _openMarket(d + 1, nowTs);
            uint256 q = _quotaOne(d + 1);
            if (q == 0) continue;
            vm.prank(U);
            votingA.commit(d + 1, _h(address(votingA), d + 1, 1), uint96(q), 0);
            vm.prank(U);
            votingB.commit(d + 1, _h(address(votingB), d + 1, 1), uint96(q), 0);
        }
        (uint256 ua, uint256 ub) = _commitAt(90, T0 + 80 hours + 25 * DELTA);
        reportGas("commit single-contract (24-day voter)", ua, 0);
        reportGas("commit split (24-day voter)", ub, 0);
        log("  split vs single-contract (bp)", int256((int256(ub) - int256(ua)) * 10000 / int256(ua)));
    }
}
