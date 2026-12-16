// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, MarketsStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {Staking} from "../../src/Staking.sol";
import {IStaking} from "../../src/interfaces/IStaking.sol";
import {Outcome} from "../../src/Outcome.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {PayIn, PayOut} from "../../src/interfaces/UnrigTypes.sol";
import {Windows} from "../../src/lib/Windows.sol";

/// Gas on the critical paths of Community Sovereign Voting and staking.
/// Callees: the real SovereignVoting, the real Staking (single-contract layout: one contract is both the global
/// ledger and the personal ledger), the real Outcome and the real Token; only Admin and Markets are stubs (on these
/// paths the only stub read is Markets.brief, reached through Outcome.commitGate).
/// Cold/warm convention as in MarketsGas: all scaffolding is in setUp, and the measured call is the first touch in
/// this test function's transaction.
contract VotingStakingGasTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    Staking stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address constant TREASURY = address(0x7A5E);
    address constant GENESIS = address(0x9E11);
    address constant V2 = address(0x1102);
    address constant V3 = address(0x1103);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant U0 = T0 - 30 days;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;

    uint256 constant MID = 1;
    uint256 constant MID2 = 2;
    uint40 END;

    uint96 constant STAKE = 100_000e18;
    uint96 constant VOTE = 10_000e18;
    bytes32 constant SALT = keccak256("salt");

    function setUp() public {
        vm.warp(T0);
        admin = new AdminStub();
        markets = new MarketsStub();
        unrig = new Token(address(this), address(this), TREASURY, GENESIS);
        ERC20Mock a0 = new ERC20Mock("Dai Stablecoin (mock)", "DAI", 18);
        ERC20Mock a1 = new ERC20Mock("Wrapped Ether (mock)", "WETH", 18);

        // Staking and Outcome both fix the SovereignVoting address in their constructors, and SovereignVoting needs
        // both of theirs, so compute the SovereignVoting address first
        address predictedVoting = _addrOf(address(this), vm.getNonce(address(this)) + 2);
        StakingCfg memory c = StakingCfg({
            voting: predictedVoting,
            token: address(unrig),
            asset0: address(a0),
            asset1: address(a1),
            converter: address(0xC0f7),
            ledger: address(0),
            staking: address(0),
            u0: U0,
            minterIndex: 0
        });
        stk = new Staking(c);
        o = new Outcome(address(markets), address(admin), predictedVoting);
        voting = new SovereignVoting(address(stk), address(o), U0);
        assertEq(address(voting), predictedVoting, "predicted voting addr");

        END = uint40(T0 + 1 days);
        markets.setBrief(MID, CREATOR, END, 3, uint40(T0));
        markets.setBrief(MID2, CREATOR, END, 3, uint40(T0));

        // Each of the three voters stakes once (staking itself is measured too, see test_gas_stake_more)
        _fundAndStake(address(this));
        _fundAndStake(V2);
        _fundAndStake(V3);

        // Move into the commit phase: nobody reported locally, so commits open from E+120h
        vm.warp(uint256(END) + Windows.B120);

        // MID2 already has another voter's commit, for the "case already open, not the first commit" level
        vm.prank(V3);
        voting.commit(MID2, _hash(MID2, V3, 1), VOTE, 0);
    }

    function _addrOf(address deployer, uint64 nonce) internal pure returns (address) {
        bytes memory data;
        if (nonce <= 0x7f) {
            data = abi.encodePacked(bytes1(0xd6), bytes1(0x94), deployer, uint8(nonce));
        } else {
            data = abi.encodePacked(bytes1(0xd7), bytes1(0x94), deployer, bytes1(0x81), uint8(nonce));
        }
        return address(uint160(uint256(keccak256(data))));
    }

    function _fundAndStake(address who) internal {
        unrig.transfer(who, uint256(STAKE) * 2);
        vm.startPrank(who);
        unrig.approve(address(stk), type(uint256).max);
        stk.stake(STAKE, 0);
        vm.stopPrank();
    }

    /// Commit hash as checked in SovereignVoting._reveal: includes the chain ID and the contract address, so it cannot
    /// be replayed across chains or deployments
    function _hash(uint256 mid, address voter, uint8 option) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), mid, voter, option, SALT));
    }

    // ══════════════ Staking ══════════════

    function test_gas_stake_more() public {
        bytes memory d = abi.encodeCall(IStaking.stake, (STAKE, 0));
        uint256 snap = vm.snapshotState();
        uint256 g = gasBefore();
        (bool ok,) = address(stk).call(d);
        uint256 used = gasAfter(g);
        assertTrue(ok, "stake");
        vm.revertToState(snap);
        uint256 lim = minGasLimit(address(stk), d, 60_000, 3_000_000);
        assertUnderCap(lim, "stake");
        reportGas("stake top-up", used, lim);
    }

    function test_gas_unstake() public {
        bytes memory d = abi.encodeCall(IStaking.unstake, (STAKE / 2, 0));
        uint256 snap = vm.snapshotState();
        uint256 g = gasBefore();
        (bool ok,) = address(stk).call(d);
        uint256 used = gasAfter(g);
        assertTrue(ok, "unstake");
        vm.revertToState(snap);
        uint256 lim = minGasLimit(address(stk), d, 60_000, 3_000_000);
        reportGas("unstake half (nothing locked)", used, lim);
    }

    // ══════════════ Voting ══════════════

    /// First commit on a case: reads Outcome.commitGate once to open the case, and writes Case
    function test_gas_commit_first_in_case() public {
        bytes memory d = abi.encodeCall(SovereignVoting.commit, (MID, _hash(MID, address(this), 1), VOTE, 0));
        uint256 snap = vm.snapshotState();
        uint256 g = gasBefore();
        (bool ok,) = address(voting).call(d);
        uint256 used = gasAfter(g);
        assertTrue(ok, "commit");
        vm.revertToState(snap);
        uint256 lim = minGasLimit(address(voting), d, 80_000, 3_000_000);
        assertUnderCap(lim, "commit first");
        reportGas("commit first in case (open case + lock allowance)", used, lim);
    }

    /// Case already open: Outcome is not read again
    function test_gas_commit_later() public {
        bytes memory d = abi.encodeCall(SovereignVoting.commit, (MID2, _hash(MID2, address(this), 1), VOTE, 0));
        uint256 snap = vm.snapshotState();
        uint256 g = gasBefore();
        (bool ok,) = address(voting).call(d);
        uint256 used = gasAfter(g);
        assertTrue(ok, "commit later");
        vm.revertToState(snap);
        uint256 lim = minGasLimit(address(voting), d, 80_000, 3_000_000);
        reportGas("commit later in case", used, lim);
    }

    function test_gas_reveal() public {
        vm.prank(V2);
        voting.commit(MID2, _hash(MID2, V2, 1), VOTE, 0);
        vm.warp(uint256(END) + Windows.B144);
        bytes memory d = abi.encodeCall(SovereignVoting.reveal, (MID2, 1, SALT));
        uint256 snap = vm.snapshotState();
        uint256 g = gasBefore();
        vm.prank(V2);
        (bool ok,) = address(voting).call(d);
        uint256 used = gasAfter(g);
        assertTrue(ok, "reveal");
        vm.revertToState(snap);
        reportGas("reveal (second vote)", used, 0);
    }

    function test_gas_withdraw_commit() public {
        vm.prank(V2);
        voting.commit(MID2, _hash(MID2, V2, 1), VOTE, 0);
        bytes memory d = abi.encodeCall(SovereignVoting.withdrawCommit, (MID2));
        uint256 snap = vm.snapshotState();
        uint256 g = gasBefore();
        vm.prank(V2);
        (bool ok,) = address(voting).call(d);
        uint256 used = gasAfter(g);
        assertTrue(ok, "withdraw");
        vm.revertToState(snap);
        reportGas("withdrawCommit (take back the commit)", used, 0);
    }

    function test_gas_views() public {
        uint256 g = gasBefore();
        voting.caseOf(MID2);
        reportGas("caseOf", gasAfter(g), 0);

        g = gasBefore();
        voting.ballotOf(MID2, V3);
        reportGas("ballotOf", gasAfter(g), 0);

        g = gasBefore();
        voting.tallyOf(MID2);
        reportGas("tallyOf", gasAfter(g), 0);

        g = gasBefore();
        stk.stakeOf(address(this));
        reportGas("stakeOf", gasAfter(g), 0);
    }
}
