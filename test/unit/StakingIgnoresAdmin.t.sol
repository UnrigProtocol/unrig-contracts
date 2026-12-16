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
import {PayOut} from "../../src/interfaces/UnrigTypes.sol";
import {Vm} from "../base/Vm.sol";

/// Implements no interface: every selector reverts.
/// Used to show that Staking and SovereignVoting read nothing from Admin.
contract GateOnlyAdmin {
    fallback() external payable {
        revert("admin: unexpected selector");
    }
}

/// Replaces Admin with a probe that always reverts, then runs every staking and voting path.
/// If they all go through, Staking and SovereignVoting never read anything from Admin.
contract StakingIgnoresAdminTest is TestBase {
    GateOnlyAdmin admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address constant U = address(0x8501);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;
    uint40 END;
    bytes32 constant SALT = keccak256("h5");

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new GateOnlyAdmin();
        markets = new MarketsStub();
        unrig = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0 = new ERC20Mock("DAI", "DAI", 18);
        a1 = new ERC20Mock("WETH", "WETH", 18);

        address predicted = _addr(address(this), vm.getNonce(address(this)) + 2);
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
        assertEq(address(voting), predicted, "voting");

        END = uint40(T0 + 1 days);
        markets.setBrief(1, CREATOR, END, 3, uint40(T0));

        unrig.transfer(U, 2_000_000e18);
        vm.startPrank(U);
        unrig.approve(address(stk), type(uint256).max);
        stk.stake(1_000_000e18, 0);
        vm.stopPrank();
    }

    function _addr(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _inject(uint256 amt) internal {
        a0.mint(address(stk), amt);
        stk.inject(address(a0));
    }

    /// Normal path: stake, inject, advance, commit, reveal, classify, claim and unstake, all in one run.
    /// The Admin probe always reverts, so getting through means neither contract read anything from Admin.
    function test_staking_and_voting_only_read_gate() public {
        vm.warp(T0 + 80 hours);
        _inject(3_000e18);
        stk.advance(type(uint32).max);

        vm.warp(END + Windows.B120);
        stk.advance(type(uint32).max);
        vm.prank(U);
        voting.commit(1, keccak256(abi.encode(block.chainid, address(voting), uint256(1), U, uint8(1), SALT)), 1e18, 0);

        vm.warp(END + Windows.B144);
        vm.prank(U);
        voting.reveal(1, 1, SALT);

        vm.warp(END + Windows.B168 + 3 * DELTA);
        stk.advance(type(uint32).max);
        stk.classifyBallots(U, type(uint32).max);

        vm.prank(U);
        stk.claimReward(PayOut(false, false), type(uint32).max);
        vm.prank(U);
        stk.unstake(1e18, type(uint32).max);
        vm.prank(U);
        stk.stake(1e18, type(uint32).max);
    }

    // ═══════════════ Last ballot is a withdrawn one: the full top-up is still paid ═══════════════

    /// From the last lines of the `_classify` pseudocode:
    /// "`nDone_g += 1`; `if nDone_g == nBallots_g: ready_g = true;`
    ///  `if W_g > 0 && t1 > sB: owed += 100·W_g·(aE − aAt[g+1])`  // regardless of the last ballot's kind";
    /// "`if a == 0: b.state = FREE`  // a withdrawn ballot; SovereignVoting is not read".
    ///
    /// This test puts two ballots on the same key, with the withdrawn one last:
    /// commit on mid 1 (to be voted correctly), then on mid 2, then withdraw mid 2.
    /// Bucket order is commit order, so with a classification budget of 1, mid 1 is classified first and the
    /// withdrawn ballot comes last. The full top-up when the key becomes ready must still be paid; moving it into
    /// the "last ballot is WIN" branch would drop it.
    function test_withdrawn_last_ballot_still_tops_up() public {
        // Both markets share endTime ⇒ same R ⇒ same period key g
        markets.setBrief(2, CREATOR, END, 3, uint40(T0));

        vm.warp(T0 + 80 hours);
        _inject(3_000e18);
        stk.advance(type(uint32).max);

        // -- Commit: mid 1 first (to be voted correctly), then mid 2 (withdrawn right after) --
        vm.warp(END + Windows.B120);
        stk.advance(type(uint32).max);
        vm.prank(U);
        voting.commit(
            1, keccak256(abi.encode(block.chainid, address(voting), uint256(1), U, uint8(1), SALT)), 100_000e18, 0
        );
        vm.prank(U);
        voting.commit(
            2, keccak256(abi.encode(block.chainid, address(voting), uint256(2), U, uint8(1), SALT)), 50_000e18, 0
        );
        vm.prank(U);
        voting.withdrawCommit(2);

        uint32 j = 0;
        assertEq(uint256(stk.keyAt(U, j).nBallots), 2, "precondition: two ballots on this key");

        // -- Reveal mid 1 (a lone vote wins, so it classifies as WIN) --
        vm.warp(END + Windows.B144);
        vm.prank(U);
        voting.reveal(1, 1, SALT);

        // -- Classify only the first ballot: the key is not ready yet --
        vm.warp(END + Windows.B168 + 2 hours);
        stk.advance(type(uint32).max);
        stk.classifyBallots(U, 1);
        assertEq(uint256(stk.keyAt(U, j).nDone), 1, "precondition: one ballot classified before the top-up");
        assertFalse(stk.keyAt(U, j).ready, "precondition: key not ready before the top-up");
        uint96 W = stk.keyAt(U, j).W;
        assertTrue(W > 0, "precondition: the key has a correct-vote amount, else the top-up is always 0");

        // -- Move lastAt past bnd(g+1) (the `late` bit must be true), but classify nothing more --
        vm.warp(END + Windows.B168 + 7 days);
        _inject(2_000e18);
        stk.advance(type(uint32).max);
        stk.classifyBallots(U, 0);

        _assertLastBallotTopUp(j, W);
    }

    /// Snapshot → classify the last ballot → check the top-up to the wei. Split out to stay within the legacy
    /// pipeline's 16-slot stack limit.
    function _assertLastBallotTopUp(uint32 j, uint96 W) internal {
        uint32 g = stk.keyAt(U, j).g;
        (uint256 o0, uint256 o1) = stk.xOwed(U);
        (uint256 ap0, uint256 ap1) = stk.xAPaid(U);
        (uint256 s0, uint256 s1) = stk.xAAt(g + 1);
        (uint256 p0, uint256 p1) = stk.xPoolOwed(U);
        assertTrue(ap0 > s0, "precondition: the accumulator really moved over [bnd(g+1), lastAt), else the top-up is 0");

        stk.classifyBallots(U, 1);

        // The last ballot is the withdrawn one
        assertEq(uint256(stk.ballotRaw(U, 2).state), 5, "precondition: last classified ballot is withdrawn (FREE)");
        assertEq(uint256(stk.keyAt(U, j).nDone), 2, "key is ready");
        assertTrue(stk.keyAt(U, j).ready, "ready is set");
        assertEq(uint256(stk.keyAt(U, j).W), uint256(W), "a withdrawn ballot does not enter W; not a single wei added");

        (uint256 n0, uint256 n1) = stk.xOwed(U);
        assertEq(n0 - o0, 100 * uint256(W) * (ap0 - s0), unicode"asset 0: full top-up 100·W·(aPaid − aAt[g+1])");
        assertEq(n1 - o1, 100 * uint256(W) * (ap1 - s1), "asset 1: same formula");
        assertTrue(n0 - o0 > 0, "precondition: nonzero top-up, else this test is 0 == 0");

        (uint256 q0, uint256 q1) = stk.xPoolOwed(U);
        assertEq(q0, p0, "the top-up leaves poolOwed unchanged (asset 0)");
        assertEq(q1, p1, "the top-up leaves poolOwed unchanged (asset 1)");
    }

    // ═══════════════ RewardRecycled: the event reconciled with the rec table ═══════════════

    /// "`emit RewardRecycled(ASSET[a], uint32(key), r, kind, from)`
    /// // kind is the `UnrigTypes.sol` enum `RecycleKind`: 0 end-of-window re-injection, 1 nothing staked,
    /// // 2 clipped boost"; "the sum of `RewardRecycled` over the three kinds = the total of the rec entries".
    ///
    /// This test produces kind 1 (IDLE_RELEASE, orphan re-injection while nothing is staked):
    /// bring the global `D` to 0 (the only staker unstakes everything), then inject and move past a boundary;
    /// what is released over that span has nobody to claim it and is re-injected as is.
    /// The other two kinds (0 end-of-window re-injection, 2 clipped boost) need longer timelines (a losing key
    /// reaching the end of its window / a clipped boost being written back).
    function test_RewardRecycled_idle_release_reconciles_with_rec() public {
        vm.warp(T0 + 80 hours);
        vm.prank(U);
        stk.unstake(1_000_000e18, type(uint32).max);
        assertEq(uint256(stk.globalRaw().D), 0, "precondition: global D is 0, so nobody can claim this span's release");

        uint256 nRec0 = uint256(stk.assetRaw(0).nRec);
        _inject(1_000e18);

        vm.warp(T0 + 80 hours + 3 * DELTA);
        stk.advance(type(uint32).max);

        // The orphan re-injection is emitted during the global sync (`_syncG` → `StakingGlobal._writeCutG`:
        // `if (cut.D == 0) …`), not in `advance`'s boundary processing: with no votes there are no pending
        // boundaries and `_step` never runs. So it has to be triggered through an entry point that syncs: here U
        // stakes again, and the sync happens before the new stake is credited, while `D` is still 0.
        vm.recordLogs();
        vm.prank(U);
        stk.stake(1e18, 0);

        (uint256 cnt, uint256 sum, uint8 kindSeen, uint32 keySeen, address fromSeen) = _scanRecycled();
        assertTrue(cnt > 0, "precondition: a re-injection event was really emitted, else the test checks nothing");
        assertEq(uint256(kindSeen), 1, "kind = 1 (IDLE_RELEASE, nothing staked)");
        assertEq(fromSeen, address(0), "kinds 0/1 are not triggered by an account, so from is the zero address");
        assertTrue(sum > 0, "precondition: nonzero re-injected amount");

        // Sum of the events == last entry of the rec table's prefix sums
        uint32 nRec = stk.assetRaw(0).nRec;
        assertTrue(uint256(nRec) > nRec0, "precondition: the rec table really gained a new entry");
        assertEq(uint256(stk.entryRaw(0, true, nRec).s0), sum, "sum of events == last rec prefix sum");
        assertEq(uint256(stk.entryRaw(0, true, nRec).key), uint256(keySeen), "entry key == the event's period");

        // Nothing was injected for asset 1: no event and no new entry (the two assets are kept apart)
        assertEq(uint256(stk.assetRaw(1).nRec), 0, "asset 1 never injected, so its rec table is empty");
    }

    /// Collects the recorded `RewardRecycled` events: count, total amount, and three fields of the last one.
    /// Split out because a few more locals in the main test would hit the 16-slot stack limit.
    function _scanRecycled() internal returns (uint256 cnt, uint256 sum, uint8 kind, uint32 key, address from) {
        bytes32 top = keccak256("RewardRecycled(address,uint32,uint256,uint8,address)");
        Vm.Log[] memory L = vm.getRecordedLogs();
        for (uint256 i = 0; i < L.length; ++i) {
            if (L[i].emitter != address(stk) || L[i].topics[0] != top) continue;
            (uint32 k, uint256 amt, uint8 kd, address fr) = abi.decode(L[i].data, (uint32, uint256, uint8, address));
            // The asset is in topics[1] (indexed): a == 0 must be ASSET0
            assertEq(address(uint160(uint256(L[i].topics[1]))), address(a0), "event asset == ASSET0");
            assertTrue(kd <= 2, "kind can only be 0 / 1 / 2");
            ++cnt;
            sum += amt;
            (kind, key, from) = (kd, k, fr);
        }
    }

    /// Positive control: the probe really does block other selectors; otherwise the tests above prove nothing
    function test_probe_really_blocks_other_selectors() public {
        (bool ok,) = address(admin).call(abi.encodeWithSignature("treasury()"));
        assertFalse(ok, "the probe reverts on every selector");
    }
}
