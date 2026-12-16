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

/// On the same timeline, after every action, the single-contract layout and the three-contract layout
/// (`StakeLedger` + `StakeFund` + `StakeVote`) agree to the wei on each user's `owed`, `poolOwed`, `aPaid`, `lastAt`,
/// unstakeable amount and available allowance.
///
/// Both sides compile the same `StakingPersonal` engine source. The only differences: the three gate hooks are
/// inline in the single-contract layout and moved to `StakeVote` in the three-contract layout; the `_b*` boundary
/// hooks are internal functions in the single-contract layout and cross-contract calls to `StakeLedger` in the
/// three-contract layout.
contract StakingLayoutEquivalenceTest is TestBase {
    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;

    address constant CREATOR = address(0xC0);
    address constant V1 = address(0xF001);
    address constant V2 = address(0xF002);

    // Single-contract layout
    AdminStub adminA;
    MarketsStub marketsA;
    Token tokA;
    ERC20Mock a0A;
    ERC20Mock a1A;
    Staking one;
    Outcome outA;
    SovereignVoting votingA;

    // Three-contract layout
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
        for (uint256 i = 0; i < 2; ++i) {
            address u = i == 0 ? V1 : V2;
            tokA.transfer(u, 2_000_000e18);
            tokB.transfer(u, 2_000_000e18);
            vm.startPrank(u);
            tokA.approve(address(one), type(uint256).max);
            tokB.approve(address(fund), type(uint256).max);
            vm.stopPrank();
        }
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
        returns (StakingCfg memory)
    {
        return StakingCfg({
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
        assertEq(address(votingA), pVoting, "votingA");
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

        // In all three contracts `VOTING_` is the real SovereignVoting; only the fund ledger's "who may call
        // escrow" points to the vote ledger
        StakingCfg memory cl = _cfg(pVoting, address(tokB), address(a0B), address(a1B), address(0), pFund);
        ledger = new StakeLedger(cl);

        StakingCfg memory cf = _cfg(pVoting, address(tokB), address(a0B), address(a1B), address(ledger), pFund);
        fund = new StakeFund(cf, pVote);
        assertEq(address(fund), pFund, "fund addr");

        vote = new StakeVote(pVoting, address(fund), address(tokB), U0, 0);
        assertEq(address(vote), pVote, "vote addr");

        outB = new Outcome(address(marketsB), address(adminB), pVoting);
        votingB = new SovereignVoting(address(vote), address(outB), U0);
        assertEq(address(votingB), pVoting, "votingB");
    }

    // ----- The same action on both sides -----

    function _stake(address u, uint96 amt) internal {
        vm.prank(u);
        one.stake(amt, type(uint32).max);
        vm.prank(u);
        fund.stake(amt, type(uint32).max);
    }

    function _unstake(address u, uint96 amt) internal {
        vm.prank(u);
        one.unstake(amt, type(uint32).max);
        vm.prank(u);
        fund.unstake(amt, type(uint32).max);
    }

    function _advance() internal {
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);
    }

    function _inject(uint256 amt) internal {
        a0A.mint(address(one), amt);
        one.inject(address(a0A));
        a1A.mint(address(one), amt / 3);
        one.inject(address(a1A));
        a0B.mint(address(ledger), amt);
        ledger.inject(address(a0B));
        a1B.mint(address(ledger), amt / 3);
        ledger.inject(address(a1B));
    }

    function _classify(address u) internal {
        one.classifyBallots(u, type(uint32).max);
        fund.classifyBallots(u, type(uint32).max);
    }

    function _openMarket(uint256 mid, uint256 nowTs) internal {
        marketsA.setBrief(mid, CREATOR, uint40(nowTs - 121 hours), 3, uint40(nowTs - 200 hours));
        marketsB.setBrief(mid, CREATOR, uint40(nowTs - 121 hours), 3, uint40(nowTs - 200 hours));
    }

    function _h(address voting_, uint256 mid, address v, uint8 opt, bytes32 salt) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, voting_, mid, v, opt, salt));
    }

    function _commit(address u, uint256 mid, uint96 amt, bytes32 salt) internal {
        vm.prank(u);
        votingA.commit(mid, _h(address(votingA), mid, u, 1, salt), amt, 0);
        vm.prank(u);
        votingB.commit(mid, _h(address(votingB), mid, u, 1, salt), amt, 0);
    }

    function _reveal(address u, uint256 mid, bytes32 salt) internal {
        vm.prank(u);
        votingA.reveal(mid, 1, salt);
        vm.prank(u);
        votingB.reveal(mid, 1, salt);
    }

    // ----- Wei-for-wei comparison -----

    // The two layouts have different slot bases: the single-contract layout is
    // `Staking is StakingGlobal, StakingPersonal`, with the global ledger's slots first (acct1 lands at 16); in the
    // three-contract layout it is `StakeFund is StakingPersonal` (acct1 = 0).
    uint256 constant B_ONE = 16; // acct1 in the single-contract layout
    uint256 constant B_FUND = 0; // acct1 in the fund ledger
    // Relative offsets (same on both sides): acct1 +0, acct2 +1, owed +2, aPaid +3, poolOwed +4

    function _cmp(address u, string memory tag) internal view {
        _eqSlot(u, 0, tag, " acct1");
        _eqSlot(u, 1, tag, " acct2");
        _eqSlot(u, 3, tag, " aPaid0");
        _eqSlotNext(u, 3, tag, " aPaid1");
        _eqSlot(u, 2, tag, " owed0");
        _eqSlotNext(u, 2, tag, " owed1");
        _eqSlot(u, 4, tag, " poolOwed0");
        _eqSlotNext(u, 4, tag, " poolOwed1");
    }

    function _eqSlot(address u, uint256 off, string memory tag, string memory what) internal view {
        assertEq(
            vm.load(address(fund), keccak256(abi.encode(u, B_FUND + off))),
            vm.load(address(one), keccak256(abi.encode(u, B_ONE + off))),
            string.concat(tag, what)
        );
    }

    /// The second element of a `uint256[2]` is at base+1
    function _eqSlotNext(address u, uint256 off, string memory tag, string memory what) internal view {
        assertEq(
            vm.load(address(fund), bytes32(uint256(keccak256(abi.encode(u, B_FUND + off))) + 1)),
            vm.load(address(one), bytes32(uint256(keccak256(abi.encode(u, B_ONE + off))) + 1)),
            string.concat(tag, what)
        );
    }

    // ===== Layout equivalence =====

    /// A 16-day timeline: stake, inject, commit, reveal, classify, unstake; after every action the two layouts are
    /// compared to the wei
    function test_two_layouts_are_wei_identical() public {
        _stake(V1, 1_000_000e18);
        _stake(V2, 500_000e18);
        vm.warp(T0 + 80 hours);
        _cmp(V1, "s0-1");
        _cmp(V2, "s0-2");

        _inject(3_000e18);
        bytes32 salt = keccak256("tsh");
        bool[32] memory did;

        for (uint256 d = 0; d < 16; ++d) {
            uint256 nowTs = T0 + 80 hours + d * DELTA;
            vm.warp(nowTs);
            _advance();

            if (d > 0 && did[d - 1]) _reveal(V1, d, salt);

            uint256 mid = d + 1;
            _openMarket(mid, nowTs);
            uint256 qA = _quotaOne(V1, mid);
            uint256 qB = _quotaVote(V1, mid);
            assertEq(qB, qA, string.concat("quota d", _u(d)));
            if (qA > 0) {
                _commit(V1, mid, uint96(qA), salt);
                did[d] = true;
            }

            vm.warp(nowTs + 11 hours);
            _advance();
            _classify(V1);
            _cmp(V1, string.concat("d", _u(d), "-1"));
            _cmp(V2, string.concat("d", _u(d), "-2"));

            if (d % 3 == 0) {
                _inject(500e18);
                _cmp(V1, string.concat("inj", _u(d)));
            }
            if (d % 5 == 0) {
                _stake(V2, 1_000e18);
                _cmp(V2, string.concat("stk", _u(d)));
            }
            if (d % 7 == 0) {
                _unstake(V2, 500e18);
                _cmp(V2, string.concat("unstk", _u(d)));
            }
        }
    }

    /// The single-contract layout's previewQuota and the vote ledger's quotaOf must return the same value
    function _quotaOne(address u, uint256 mid) internal returns (uint256 q) {
        (,,, uint40 st) = marketsA.brief(mid);
        (bool ok, bytes memory ret) = address(one)
            .call(abi.encodeWithSignature("previewQuota(address,uint256,uint40,uint32)", u, mid, st, uint32(0)));
        assertFalse(ok, "preview reverts");
        if (ret.length < 36) return 0;
        assembly { q := mload(add(ret, 0x24)) }
    }

    function _quotaVote(address u, uint256 mid) internal returns (uint256) {
        (,,, uint40 st) = marketsB.brief(mid);
        return vote.quotaOf(u, mid, st);
    }

    // ===== The test above only runs a happy-path timeline =====

    /// Withdraw and reduce: the reduce branch of `setVoteEscrow` (constant steps, no advancing, never reverts on
    /// allowance) must match in both layouts
    function test_withdraw_and_reduce() public {
        _stake(V1, 1_000_000e18); // stake at T0: the allowance looks back to nowTs − 72h, a later stake gives 0
        vm.warp(T0 + 80 hours);
        _inject(2_000e18);
        bytes32 salt = keccak256("wd");

        uint256 nowTs = T0 + 80 hours;
        _openMarket(1, nowTs);
        uint256 q = _quotaOne(V1, 1);
        assertTrue(q > 0, "allowance");
        _commit(V1, 1, uint96(q), salt);
        _cmp(V1, "wd-commit");

        // reduce to half
        vm.prank(V1);
        votingA.commit(1, _h(address(votingA), 1, V1, 1, salt), uint96(q / 2), 0);
        vm.prank(V1);
        votingB.commit(1, _h(address(votingB), 1, V1, 1, salt), uint96(q / 2), 0);
        _cmp(V1, "wd-reduce");

        // withdraw
        vm.prank(V1);
        votingA.withdrawCommit(1);
        vm.prank(V1);
        votingB.withdrawCommit(1);
        _cmp(V1, "wd-withdraw");

        // classify after withdrawing (takes the FREE branch)
        vm.warp(nowTs + 8 * DELTA);
        _advance();
        _classify(V1);
        _cmp(V1, "wd-classify");
    }

    /// Governance failure (zero votes) → classified as EXEMPT; `X` and `owed` must match in both layouts
    function test_gov_failure_exempt() public {
        _stake(V1, 1_000_000e18);
        vm.warp(T0 + 80 hours);
        _inject(2_000e18);
        bytes32 salt = keccak256("gf");

        uint256 nowTs = T0 + 80 hours;
        _openMarket(1, nowTs);
        uint256 q = _quotaOne(V1, 1);
        _commit(V1, 1, uint96(q), salt);

        // nobody reveals → zero votes → governance failure → classified as EXEMPT
        vm.warp(nowTs + 10 * DELTA);
        _advance();
        _classify(V1);
        _cmp(V1, "gf-1");

        vm.warp(nowTs + 20 * DELTA);
        _advance();
        _classify(V1);
        _cmp(V1, "gf-2");
    }

    /// Several voters on one key: two voters vote in the same period, and the global-ledger aggregates must match
    /// in both layouts
    function test_two_voters_same_key() public {
        _stake(V1, 1_000_000e18);
        _stake(V2, 800_000e18);
        vm.warp(T0 + 80 hours);
        _inject(2_000e18);
        bytes32 salt = keccak256("two");

        uint256 nowTs = T0 + 80 hours;
        _openMarket(1, nowTs);
        _openMarket(2, nowTs);
        uint256 q1 = _quotaOne(V1, 1);
        uint256 q2 = _quotaOne(V2, 2);
        assertTrue(q1 > 0 && q2 > 0, "both voters need an allowance, otherwise this test checks nothing");
        _commit(V1, 1, uint96(q1), salt);
        _commit(V2, 2, uint96(q2), salt);
        _cmp(V1, "two-1");
        _cmp(V2, "two-2");

        vm.warp(nowTs + DELTA);
        _advance();
        _reveal(V1, 1, salt);
        _reveal(V2, 2, salt);

        vm.warp(nowTs + 9 * DELTA);
        _advance();
        _classify(V1);
        _classify(V2);
        _cmp(V1, "two-1b");
        _cmp(V2, "two-2b");
    }

    /// `maxClassify` runs out partway through the keys: with too small a classification budget, both layouts must
    /// stop at the same point
    function test_classify_budget_in_the_middle() public {
        _stake(V1, 1_000_000e18);
        vm.warp(T0 + 80 hours);
        _inject(2_000e18);
        bytes32 salt = keccak256("mc");
        bool[8] memory did;

        for (uint256 d = 0; d < 6; ++d) {
            uint256 nowTs = T0 + 80 hours + d * DELTA;
            vm.warp(nowTs);
            _advance();
            if (d > 0 && did[d - 1]) _reveal(V1, d, salt);
            _openMarket(d + 1, nowTs);
            uint256 q = _quotaOne(V1, d + 1);
            if (q > 0) {
                _commit(V1, d + 1, uint96(q), salt);
                did[d] = true;
            }
        }
        vm.warp(T0 + 80 hours + 12 * DELTA);
        _advance();

        // budgets of only 1, 2, 3: each run stops partway through the keys
        for (uint32 budget = 1; budget <= 3; ++budget) {
            one.classifyBallots(V1, budget);
            fund.classifyBallots(V1, budget);
            _cmp(V1, string.concat("mc-", _u(budget)));
        }
        // finally, no limit
        _classify(V1);
        _cmp(V1, "mc-all");
    }

    /// Every `_commit` in the tests above passes `maxClassify = 0` and each day calls `_classify` separately, so the
    /// path where commit itself classifies is never reached.
    /// The order is `_settleAndClassify` → `ClassifyFirst` → only then `_quota`; an allowance computed before
    /// classification would read `W` / `X` not yet written, so `lockedQ` would be too large and the allowance too
    /// small. This test sets up a matured but unclassified ballot plus a commit that carries its own classification
    /// budget.
    function test_quota_is_computed_after_classification() public {
        _stake(V1, 1_000_000e18);
        vm.warp(T0 + 80 hours);
        _inject(2_000e18);
        bytes32 salt = keccak256("qc");

        // Day 1: vote on market 1 with no classification budget
        uint256 d0 = T0 + 80 hours;
        vm.warp(d0);
        _advance();
        _openMarket(1, d0);
        uint256 q1 = _quotaOne(V1, 1);
        assertTrue(q1 > 0, "q1");
        _commitWith(V1, 1, uint96(q1), salt, 0);

        // Day 2: reveal; this ballot will be WIN
        vm.warp(d0 + DELTA);
        _advance();
        _reveal(V1, 1, salt);

        // Past R and the period boundary, but deliberately no classification call: the ballot has matured but is
        // still pending
        vm.warp(d0 + 9 * DELTA);
        _advance();

        // Day 9: vote on market 2 with a classification budget.
        // The single-contract layout first classifies market 1 as WIN in `_escrowUp` (that key's c − W shrinks →
        // used shrinks → the allowance grows), then computes the allowance; the three-contract layout must match.
        _openMarket(2, d0 + 9 * DELTA);
        // Two allowances: computed without a classification budget (smaller) and with one (larger)
        uint256 qNoCls = _quotaOne(V1, 2);
        uint256 qCls = _quotaOneCls(V1, 2);
        log("[blind spot] allowance before classification", qNoCls);
        log("[blind spot] allowance after classification", qCls);
        assertTrue(
            qCls > qNoCls,
            "classifying writes the ready W (lockedQ drops, allowance grows); must differ or this test checks nothing"
        );

        // Commit the post-classification allowance: the single-contract layout classifies first and then computes
        // the allowance, so it passes; an implementation that checks the allowance before classification computes
        // qNoCls and reverts VoteQuotaExceeded
        uint256 qA = qCls;
        _commitWith(V1, 2, uint96(qA), salt, type(uint32).max);
        _cmp(V1, "qc-after");

        // Classify once more and compare again, to confirm the key ledgers match too
        _classify(V1);
        _cmp(V1, "qc-final");
    }

    /// previewQuota with a classification budget: returns the allowance after classification
    function _quotaOneCls(address u, uint256 mid) internal returns (uint256 q) {
        (,,, uint40 st) = marketsA.brief(mid);
        (bool ok, bytes memory ret) = address(one)
            .call(abi.encodeWithSignature("previewQuota(address,uint256,uint40,uint32)", u, mid, st, type(uint32).max));
        assertFalse(ok, "preview reverts");
        if (ret.length < 36) return 0;
        assembly { q := mload(add(ret, 0x24)) }
    }

    function _commitWith(address u, uint256 mid, uint96 amt, bytes32 salt, uint32 maxClassify) internal {
        vm.prank(u);
        votingA.commit(mid, _h(address(votingA), mid, u, 1, salt), amt, maxClassify);
        vm.prank(u);
        votingB.commit(mid, _h(address(votingB), mid, u, 1, salt), amt, maxClassify);
    }

    /// The vote ledger reads keys from a fixed-length tail window of 34 and narrows checkpoints in 32-ary layers;
    /// the semantics must match exactly. This test builds up 200 checkpoints and 20 keys and compares both layouts'
    /// allowances each time.
    function test_quota_matches_with_deep_history() public {
        _stake(V1, 1_500_000e18); // leaves balance for the daily 1 wei
        vm.warp(T0 + 80 hours);
        _inject(3_000e18);
        bytes32 salt = keccak256("deep");

        // Stake 1 wei each day to grow nCkpt; vote every 8 days to accumulate keys
        for (uint256 d = 0; d < 200; ++d) {
            uint256 nowTs = T0 + 80 hours + d * DELTA;
            vm.warp(nowTs);
            _advance();
            _stake(V1, 1); // one checkpoint per day

            if (d % 8 == 0 && d > 0) {
                _openMarket(d + 1, nowTs);
                uint256 qa = _quotaOne(V1, d + 1);
                uint256 qb = _quotaVote(V1, d + 1);
                assertEq(qb, qa, string.concat("deep-history allowance d", _u(d)));
                if (qa > 0) _commitWith(V1, d + 1, uint96(qa), salt, 0);
            }
        }

        // Compare the state once more at the end
        vm.warp(T0 + 80 hours + 205 * DELTA);
        _advance();
        _classify(V1);
        _cmp(V1, "deep-final");
        log("[deep] checkpoint count", _nCkptOf(V1));
    }

    /// Commit gas under a deep history: should be essentially independent of history length
    function test_commit_gas_is_flat_in_history() public {
        _stake(V1, 1_500_000e18);
        vm.warp(T0 + 80 hours);
        _inject(3_000e18);
        bytes32 salt = keccak256("flat");

        uint256 gShallow;
        uint256 gDeep;

        // Shallow history: vote on day 1
        uint256 nowTs = T0 + 80 hours;
        vm.warp(nowTs);
        _advance();
        _openMarket(1, nowTs);
        uint256 q = _quotaOne(V1, 1);
        vm.prank(V1);
        uint256 g0 = gasBefore();
        votingB.commit(1, _h(address(votingB), 1, V1, 1, salt), uint96(q), 0);
        gShallow = gasAfter(g0);
        log("[flat] shallow-history commit (three contracts)", gShallow);

        // Build up 150 checkpoints, then vote
        for (uint256 d = 1; d <= 150; ++d) {
            vm.warp(T0 + 80 hours + d * DELTA);
            _advance();
            _stake(V1, 1);
        }
        uint256 nowU2 = T0 + 80 hours + 151 * DELTA;
        vm.warp(nowU2);
        _advance();
        _openMarket(2, nowU2);
        uint256 q2 = _quotaOne(V1, 2);
        assertTrue(q2 > 0, "q2");
        vm.prank(V1);
        g0 = gasBefore();
        votingB.commit(2, _h(address(votingB), 2, V1, 1, salt), uint96(q2), 0);
        gDeep = gasAfter(g0);
        log("[flat] deep-history commit (three contracts)", gDeep);
        log("[flat] checkpoint count", _nCkptOf(V1));
        log("[flat] increase (bps)", int256((int256(gDeep) - int256(gShallow)) * 10000 / int256(gShallow)));

        // With 150 checkpoints the increase should be far below 100%
        assertTrue(gDeep < gShallow * 2, "a deep-history commit must cost less than twice a shallow-history one");
    }

    function _nCkptOf(address u) internal view returns (uint256) {
        return (uint256(vm.load(address(fund), keccak256(abi.encode(u, uint256(1))))) >> 64) & 0xFFFFFFFF;
    }
}
