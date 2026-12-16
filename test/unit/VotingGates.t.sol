// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, MarketsStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {Outcome} from "../../src/Outcome.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";
import {Windows} from "../../src/lib/Windows.sol";
import {CommitItem} from "../../src/interfaces/UnrigTypes.sol";

/// Each of the four `commitGate` reason codes maps to its SovereignVoting revert;
/// plus future market IDs.
contract VotingGatesTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address constant V = address(0x901E);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;
    uint256 constant MID = 1;
    uint40 END;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        markets = new MarketsStub();
        unrig = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0 = new ERC20Mock("DAI", "DAI", 18);
        a1 = new ERC20Mock("WETH", "WETH", 18);

        address predicted = _addrOf(address(this), vm.getNonce(address(this)) + 2);
        stk = new StakingOracleHarness(
            StakingCfg({
                voting: predicted,
                token: address(unrig),
                asset0: address(a0),
                asset1: address(a1),
                converter: address(0xC0f7),
                ledger: address(0),
                staking: address(0),
                u0: U0,
                minterIndex: 0
            })
        );
        o = new Outcome(address(markets), address(admin), predicted);
        voting = new SovereignVoting(address(stk), address(o), U0);
        assertEq(address(voting), predicted, "predicted voting");

        END = uint40(T0 + 1 days);
        markets.setBrief(MID, CREATOR, END, 3, uint40(T0));

        unrig.transfer(V, 1_000_000e18);
        vm.prank(V);
        unrig.approve(address(stk), type(uint256).max);
        vm.prank(V);
        stk.stake(500_000e18, 0);
    }

    function _addrOf(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _sel(bytes memory r) internal pure returns (bytes4 s) {
        if (r.length < 4) return bytes4(0);
        s = bytes4(r[0]) | (bytes4(r[1]) >> 8) | (bytes4(r[2]) >> 16) | (bytes4(r[3]) >> 24);
    }

    function _commit(uint256 mid) internal returns (bool ok, bytes4 sel) {
        vm.prank(V);
        bytes memory ret;
        (ok, ret) = address(voting)
            .call(
                abi.encodeWithSignature(
                    "commit(uint256,bytes32,uint96,uint32)", mid, bytes32(uint256(1)), uint96(1e18), uint32(0)
                )
            );
        sel = _sel(ret);
    }

    // ══════════════ The four reason codes ══════════════

    /// Code 1 NOT_FOUND → `MarketNotFound(mid)`
    function test_code1_market_not_found() public {
        vm.warp(END + Windows.B120);
        (uint8 code,,,,) = o.commitGate(999);
        assertEq(uint256(code), 1, "commitGate code 1");
        (bool ok, bytes4 s) = _commit(999);
        assertFalse(ok, "must revert");
        assertEq(s, bytes4(keccak256("MarketNotFound(uint256)")), unicode"code 1 → MarketNotFound(mid)");
    }

    /// Code 2 NOT_ENDED → `MarketNotEnded(mid)` (one argument)
    function test_code2_market_not_ended() public {
        vm.warp(uint256(END) - 1);
        (uint8 code,,,,) = o.commitGate(MID);
        assertEq(uint256(code), 2, "commitGate code 2");
        (bool ok, bytes4 s) = _commit(MID);
        assertFalse(ok, "must revert");
        assertEq(s, bytes4(keccak256("MarketNotEnded(uint256)")), unicode"code 2 → MarketNotEnded(mid), one argument");
        assertTrue(s != bytes4(keccak256("MarketNotEnded(uint256,uint40)")), "there must be no two-argument version");
    }

    /// Code 3 NOT_IN_COMMIT_PHASE → `NotInCommitPhase`
    function test_code3_not_in_commit_phase() public {
        vm.warp(uint256(END) + 1 hours); // expired, but not yet at E+120h
        (uint8 code,,,,) = o.commitGate(MID);
        assertEq(uint256(code), 3, "commitGate code 3");
        (bool ok, bytes4 s) = _commit(MID);
        assertFalse(ok, "must revert");
        assertEq(s, bytes4(keccak256("NotInCommitPhase()")), unicode"code 3 → NotInCommitPhase");
    }

    /// Code 0 OPEN: allowed once the commit phase starts (positive control; without it the three tests above might be
    /// failing for some other reason)
    function test_code0_open_positive_control() public {
        vm.warp(END + Windows.B120);
        (uint8 code,,,,) = o.commitGate(MID);
        assertEq(uint256(code), 0, "commitGate OPEN");
        (bool ok,) = _commit(MID);
        assertTrue(ok, "must be allowed during the commit phase");
    }

    /// Once the case is open, Outcome is no longer called (call count 0).
    /// Shown by swapping Outcome for a reverting probe: if the second commit still queried Outcome, it would revert.
    function test_no_outcome_call_after_case_opened() public {
        vm.warp(END + Windows.B120);
        (bool ok,) = _commit(MID);
        assertTrue(ok, "the first commit opens the case");

        // Replace Outcome's code with "revert whenever called"
        vm.etch(address(o), hex"60006000fd"); // PUSH1 0 PUSH1 0 REVERT
        (bool ok2,) = _commit(MID);
        assertTrue(ok2, "Outcome must not be called again once the case is open");
    }

    /// Positive control: after the same etch, a market whose case was never opened must revert, showing the probe
    /// really blocks
    function test_probe_really_blocks_when_outcome_is_needed() public {
        vm.warp(END + Windows.B120);
        markets.setBrief(2, CREATOR, END, 3, uint40(T0));
        vm.etch(address(o), hex"60006000fd");
        (bool ok,) = _commit(2);
        assertFalse(ok, "a new case must read Outcome and the probe blocks it, so the previous test's result is real");
    }

    // ══════════════ Future market IDs ══════════════

    function test_future_market_id() public {
        vm.warp(END + Windows.B120);
        uint256 future = 4242;

        (bool ok, bytes4 s) = _commit(future);
        assertFalse(ok, "commit must revert");
        assertEq(s, bytes4(keccak256("MarketNotFound(uint256)")), unicode"future ID commit → MarketNotFound");

        vm.prank(V);
        (ok,) = address(voting).call(abi.encodeWithSignature("withdrawCommit(uint256)", future));
        assertFalse(ok, "future ID withdrawCommit must revert");

        vm.prank(V);
        (ok,) = address(voting)
            .call(abi.encodeWithSignature("reveal(uint256,uint8,bytes32)", future, uint8(0), bytes32(0)));
        assertFalse(ok, "future ID reveal must revert");

        // All state for that ID must be zero
        (uint40 E, uint8 n, uint40 st, bool opened,) = voting.caseOf(future);
        assertEq(uint256(E), 0, "E zero");
        assertEq(uint256(n), 0, "n zero");
        assertEq(uint256(st), 0, "startTime zero");
        assertFalse(opened, "the case for a future ID must not be open");
        for (uint8 opt = 0; opt < 4; ++opt) {
            assertEq(voting.votesOf(future, opt), 0, "every option of a future ID has 0 votes");
        }
        (uint96 amt, bool revealed, uint8 option) = voting.ballotOf(future, V);
        assertEq(uint256(amt), 0, "ballot amount zero");
        assertFalse(revealed, "not revealed");
        assertEq(uint256(option), 0, "option zero");
    }

    /// Once the market with that ID is created, commits work as usual: the zero values above are not a permanent
    /// rejection
    function test_becomes_usable_once_created() public {
        uint256 mid = 4242;
        markets.setBrief(mid, CREATOR, END, 3, uint40(T0));
        vm.warp(END + Windows.B120);
        (bool ok,) = _commit(mid);
        assertTrue(ok, "commits work as usual once the market is created");
    }

    // ══════════════ commitMany vs one-by-one commit ══════════════

    /// `commitMany` and one-by-one `commit` must leave bit-for-bit identical SovereignVoting and Staking state
    function test_commitMany_equals_one_by_one() public {
        markets.setBrief(2, CREATOR, END, 3, uint40(T0));
        markets.setBrief(3, CREATOR, END, 3, uint40(T0));
        vm.warp(END + Windows.B120);

        uint256 snap = vm.snapshotState();

        // Route 1: one by one
        vm.prank(V);
        voting.commit(1, bytes32(uint256(11)), 1e18, 0);
        vm.prank(V);
        voting.commit(2, bytes32(uint256(22)), 2e18, 0);
        vm.prank(V);
        voting.commit(3, bytes32(uint256(33)), 3e18, 0);
        (uint96 a1,,) = voting.ballotOf(1, V);
        (uint96 a2,,) = voting.ballotOf(2, V);
        (uint96 a3,,) = voting.ballotOf(3, V);
        (uint256 ow0one,) = stk.xOwed(V);
        (, uint40 lastUone) = stk.xAcct1(V);

        vm.revertToState(snap);

        // Route 2: a single commitMany
        CommitItem[] memory items = new CommitItem[](3);
        items[0] = CommitItem(1, bytes32(uint256(11)), 1e18, 0);
        items[1] = CommitItem(2, bytes32(uint256(22)), 2e18, 0);
        items[2] = CommitItem(3, bytes32(uint256(33)), 3e18, 0);
        vm.prank(V);
        voting.commitMany(items);
        (uint96 b1,,) = voting.ballotOf(1, V);
        (uint96 b2,,) = voting.ballotOf(2, V);
        (uint96 b3,,) = voting.ballotOf(3, V);
        (uint256 ow0many,) = stk.xOwed(V);
        (, uint40 lastUmany) = stk.xAcct1(V);

        assertEq(uint256(a1), uint256(b1), "ballot 1");
        assertEq(uint256(a2), uint256(b2), "ballot 2");
        assertEq(uint256(a3), uint256(b3), "ballot 3");
        assertEq(ow0one, ow0many, "Staking owed must be bit-for-bit identical");
        assertEq(uint256(lastUone), uint256(lastUmany), "lastAt must be bit-for-bit identical");
    }

    /// If any item in the batch fails, the whole call reverts and state is unchanged
    function test_one_bad_item_reverts_whole_batch() public {
        markets.setBrief(2, CREATOR, END, 3, uint40(T0));
        vm.warp(END + Windows.B120);

        (uint96 before1,,) = voting.ballotOf(1, V);

        CommitItem[] memory items = new CommitItem[](3);
        items[0] = CommitItem(1, bytes32(uint256(11)), 1e18, 0);
        items[1] = CommitItem(2, bytes32(uint256(22)), 2e18, 0);
        items[2] = CommitItem(999, bytes32(uint256(33)), 3e18, 0); // nonexistent market
        vm.prank(V);
        (bool ok,) = address(voting).call(abi.encodeWithSelector(SovereignVoting.commitMany.selector, items));
        assertFalse(ok, "one bad item in the batch must revert the whole call");

        (uint96 after1,,) = voting.ballotOf(1, V);
        assertEq(uint256(after1), uint256(before1), "state untouched");
        (uint96 after2,,) = voting.ballotOf(2, V);
        assertEq(uint256(after2), 0, "the second item was not written either");
    }

    /// Empty array: no revert, no state change
    function test_empty_batch_is_a_noop() public {
        vm.warp(END + Windows.B120);
        (uint256 ow0b,) = stk.xOwed(V);
        CommitItem[] memory items = new CommitItem[](0);
        vm.prank(V);
        voting.commitMany(items);
        (uint256 ow0a,) = stk.xOwed(V);
        assertEq(ow0a, ow0b, "an empty array must not change any state");
    }
}
