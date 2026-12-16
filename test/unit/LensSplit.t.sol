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
import {LensStake} from "../../src/split/LensStake.sol";
import {Windows} from "../../src/lib/Windows.sol";
import {
    UnstakePreview,
    QuotaPreview,
    KeyInfo,
    BallotInfo,
    BoostPreview,
    VotingCaseInfo,
    VotingBallotInfo,
    OptionVotes,
    ReleaseInfo,
    StakingParams
} from "../../src/interfaces/LensTypes.sol";
import {BoostKey} from "../../src/interfaces/UnrigTypes.sol";

/// `LensStake` has to recompute the derived fields of the four previews from raw storage slots. These tests run it
/// on the split layout (three contracts) and compare it field by field with the single-contract layout's own
/// previews.
contract LensSplitTest is TestBase {
    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;

    address constant CREATOR = address(0xC0);
    address constant V1 = address(0xE001);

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
    LensStake lens;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        _deployOne();
        _deployThree();
        lens = new LensStake(address(marketsB), address(votingB), address(fund), address(ledger), address(vote));

        tokA.transfer(V1, 2_000_000e18);
        tokB.transfer(V1, 2_000_000e18);
        vm.startPrank(V1);
        tokA.approve(address(one), type(uint256).max);
        tokB.approve(address(fund), type(uint256).max);
        one.stake(1_000_000e18, 0);
        fund.stake(1_000_000e18, 0);
        vm.stopPrank();
    }

    function _addr(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _cfg(address c_, address t_, address s0, address s1, address l_, address st_)
        internal
        view
        returns (StakingCfg memory c)
    {
        c = StakingCfg({
            voting: c_,
            token: t_,
            asset0: s0,
            asset1: s1,
            converter: address(0xC0f7),
            ledger: l_,
            staking: st_,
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
        address pc = _addr(address(this), vm.getNonce(address(this)) + 2);
        StakingCfg memory c = _cfg(pc, address(tokA), address(a0A), address(a1A), address(0), address(0));
        one = new Staking(c);
        outA = new Outcome(address(marketsA), address(adminA), pc);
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

    /// The single-contract layout's preview (asks Staking directly)
    function _onePreviewUnstake(address u, uint32 mc) internal returns (uint256[5] memory o) {
        (bool ok, bytes memory ret) =
            address(one).call(abi.encodeWithSignature("previewUnstake(address,uint32)", u, mc));
        assertFalse(ok, "reverts");
        for (uint256 t = 0; t < 5; ++t) {
            assembly { mstore(add(o, mul(t, 0x20)), mload(add(add(ret, 0x24), mul(t, 0x20)))) }
        }
    }

    function _onePreviewClaim(address u, uint32 mc) internal returns (uint256 a0_, uint256 a1_) {
        (bool ok, bytes memory ret) = address(one).call(abi.encodeWithSignature("previewClaim(address,uint32)", u, mc));
        assertFalse(ok, "reverts");
        assembly {
            a0_ := mload(add(ret, 0x24))
            a1_ := mload(add(ret, 0x44))
        }
    }

    // ══════════════ Tests ══════════════

    /// The most basic one: it deploys and the calls go through.
    function test_lens_split_basic_reads_work() public {
        assertEq(lens.stakeOf(V1), 1_000_000e18, "stakeOf reads from the raw slot");
        (KeyInfo[] memory ks, uint256 next) = lens.keysOf(V1, 0, 10);
        assertEq(ks.length, 0, "no votes yet, key list is empty");
        assertEq(next, 0, "next");
        BallotInfo memory b = lens.ballotState(V1, 1);
        assertEq(b.amount, 0, "never voted");
        (uint256 cnt, uint256 nk) = lens.classifyPending(V1, 0, 10);
        assertEq(cnt, 0, "no pending");
        assertEq(nk, 0, "no next");
    }

    /// `previewClaimReward` equals the single-contract layout's `previewClaim` to the wei
    function test_lens_split_previewClaim_matches_single_contract() public {
        vm.warp(T0 + 10 * DELTA);
        _inject(3_000e18);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);
        vm.warp(T0 + 20 * DELTA);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);

        (uint256 a0_, uint256 a1_) = _onePreviewClaim(V1, type(uint32).max);
        (uint256 b0, uint256 b1,,) = lens.previewClaimReward(V1, type(uint32).max);
        assertEq(b0, a0_, "previewClaim amount0 equal to the wei");
        assertEq(b1, a1_, "previewClaim amount1 equal to the wei");
        assertTrue(a0_ > 0, "there must be a dividend, otherwise this test is vacuous");
    }

    /// `previewUnstake`'s three key-ledger fields equal the single-contract layout's, and
    /// `occupied + locked == lockedUpper` holds
    function test_lens_split_previewUnstake_matches_single_contract() public {
        bytes32 salt = keccak256("lens");
        vm.warp(T0 + 80 hours);
        _inject(2_000e18);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);

        uint256 nowTs = T0 + 80 hours;
        _openMarket(1, nowTs);
        (bool ok, bytes memory ret) = address(one)
            .call(
                abi.encodeWithSignature(
                    "previewQuota(address,uint256,uint40,uint32)", V1, uint256(1), uint40(nowTs - 200 hours), uint32(0)
                )
            );
        assertFalse(ok, "reverts");
        uint256 q;
        assembly { q := mload(add(ret, 0x24)) }
        assertTrue(q > 0, "allowance");
        vm.prank(V1);
        votingA.commit(
            1, keccak256(abi.encode(block.chainid, address(votingA), uint256(1), V1, uint8(1), salt)), uint96(q), 0
        );
        vm.prank(V1);
        votingB.commit(
            1, keccak256(abi.encode(block.chainid, address(votingB), uint256(1), V1, uint8(1), salt)), uint96(q), 0
        );

        uint256[5] memory a = _onePreviewUnstake(V1, type(uint32).max);
        UnstakePreview memory u = lens.previewUnstake(V1, type(uint32).max);
        assertEq(u.stake, a[0], "stake");
        assertEq(u.lockedUpper, a[2], "lockedUpper equal");
        assertEq(u.occupied, a[3], "occupied equal");
        assertEq(u.locked, a[4], "locked equal");
        assertEq(u.free, a[1], "free");
        assertEq(u.occupied + u.locked, u.lockedUpper, "occupied + locked == lockedUpper");
        assertTrue(u.lockedUpper > 0, "there must be a locked amount, otherwise this test is vacuous");
    }

    /// `previewBoost` equals the single-contract layout's field by field
    function test_lens_split_previewBoost_matches_single_contract() public {
        _boostPlay(keccak256("boost"));

        // The single-contract layout's previewBoost
        (BoostKey[] memory ka, bool ha, uint40 sa, uint256 twa, uint256 pa0, uint256 pa1) = _onePreviewBoost(V1);
        BoostPreview memory b = lens.previewBoost(V1);

        assertEq(b.keys.length, ka.length, "same number of boost keys");
        assertTrue(ka.length > 0, "needs a ready key with W > 0, otherwise this test is vacuous");
        for (uint256 i = 0; i < ka.length; ++i) {
            assertEq(uint256(b.keys[i].g), uint256(ka[i].g), "g");
            assertEq(b.keys[i].W, ka[i].W, "W");
            assertEq(b.keys[i].boost, ka[i].boost, "boost equal to the wei");
            assertEq(b.keys[i].clipped, ka[i].clipped, "clipped equal to the wei");
            assertEq(uint256(b.keys[i].startAt), uint256(ka[i].startAt), "startAt");
            assertEq(uint256(b.keys[i].endAt), uint256(ka[i].endAt), "endAt");
        }
        assertTrue(b.held == ha, "held");
        assertEq(uint256(b.stopAt), uint256(sa), "stopAt");
        assertEq(b.totalWeight, twa, "totalWeight equal to the wei");
        assertEq(b.poolOwed0, pa0, "poolOwed0");
        assertEq(b.poolOwed1, pa1, "poolOwed1");
    }

    /// Commit → reveal → classify: builds a ready key with W > 0 (same sequence on both layouts). Returns the
    /// committed amount.
    function _boostPlay(bytes32 salt) internal returns (uint256 q) {
        vm.warp(T0 + 80 hours);
        _inject(3_000e18);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);

        uint256 nowTs = T0 + 80 hours;
        _openMarket(1, nowTs);
        q = _quotaOfOne(1);
        assertTrue(q > 0, "allowance");
        vm.prank(V1);
        votingA.commit(
            1, keccak256(abi.encode(block.chainid, address(votingA), uint256(1), V1, uint8(1), salt)), uint96(q), 0
        );
        vm.prank(V1);
        votingB.commit(
            1, keccak256(abi.encode(block.chainid, address(votingB), uint256(1), V1, uint8(1), salt)), uint96(q), 0
        );

        vm.warp(nowTs + DELTA);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);
        vm.prank(V1);
        votingA.reveal(1, 1, salt);
        vm.prank(V1);
        votingB.reveal(1, 1, salt);

        vm.warp(nowTs + 9 * DELTA);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);
        one.classifyBallots(V1, type(uint32).max);
        fund.classifyBallots(V1, type(uint32).max);
    }

    /// Lookback cap on the split layout.
    ///
    /// Targets `StakeVote._nextEffective` and the `if (has)` block in `StakeVote._quota` (a second implementation,
    /// separate from `StakingPersonal`'s).
    ///
    /// Both layouts register a second minter and both add stake after it takes effect, so the cap actually takes
    /// effect; then the results are compared to the wei: the base stays at the 1M from the effective time (not the
    /// current 2M), and the allowance is about 100k.
    function test_lens_split_previewQuota_cap_matches_single_contract() public {
        address nextMinter = address(0x11E4);
        tokA.registerMinter(nextMinter);
        tokB.registerMinter(nextMinter);
        (, uint40 effA) = tokA.minterAt(1);
        (, uint40 effB) = tokB.minterAt(1);
        assertEq(uint256(effA), uint256(effB), "precondition: same effective time on both layouts, so they compare");
        assertTrue(uint256(effA) > T0, "precondition: effective time is in the future");

        // Double the stake after the effective time: this amount does not enter the allowance base, which is what
        // gives the cap something to cut
        vm.warp(uint256(effA) + 1 hours);
        vm.startPrank(V1);
        one.stake(1_000_000e18, type(uint32).max);
        fund.stake(1_000_000e18, type(uint32).max);
        vm.stopPrank();
        assertEq(one.stakeOf(V1), 2_000_000e18, "precondition: current staked amount is 2M");
        assertEq(lens.stakeOf(V1), 2_000_000e18, "precondition: both layouts have the same staked amount");

        uint256 nowTs = uint256(effA) + 80 hours;
        vm.warp(nowTs);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);
        _openMarket(3, nowTs); // startTime = nowTs − 200h, before the effective time ⇒ capped at the effective time

        uint256 aQ = _quotaOfOne(3);
        QuotaPreview memory bq = lens.previewQuota(V1, 3, type(uint32).max);
        assertApproxRel(aQ, 100_000e18, 10_000, "precondition: the cap takes effect (uncapped it would be 200k)");
        assertTrue(
            aQ < 150_000e18, "precondition: not computed from the current 2M, else we compare two uncapped numbers"
        );
        assertEq(bq.q, aQ, "split layout's capped allowance equals the single-contract layout's to the wei");
        assertEq(
            bq.stake, 2_000_000e18, "stake column is still the current 2M (the cap applies to the base, not the stake)"
        );
    }

    // ══════════════ Nine read-only queries: pulled out of the all-zero state ══════════════

    /// Nine read-only queries: `keysOf`, `ballotState`, `classifyPending`, `releaseState`, `pendingBoundaries`,
    /// `votingCase`, `votingBallot`, `votingVotesPage`, `stakingParams`.
    ///
    /// `test_lens_split_basic_reads_work` runs in the "no votes yet, everything zero" state and its assertions are
    /// all `== 0`: empty key list, zero ballot, zero pending. They cannot check a single byte of the decoding,
    /// and Lens recomputes everything from raw slots itself: decode one bit wrong and every staking figure the
    /// frontend shows is false.
    ///
    /// This test first builds the full voting state (commit → reveal → classify, the same sequence as the
    /// `previewBoost` test), then asserts field by field. Expected values come from independent sources where
    /// possible: the committed amount from `q`, the commit hash computed in the test, and the lock end computed on
    /// the spot as `ORIGIN + (g+1+M)·PERIOD` (not via the `Windows.lockEnd` the implementation uses).
    function test_lens_split_reads_are_not_degenerate() public {
        bytes32 salt = keccak256("reads");
        uint256 nowTs = T0 + 80 hours;
        vm.warp(nowTs);
        _inject(3_000e18);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);
        _openMarket(1, nowTs);

        uint256 q = _quotaOfOne(1);
        assertTrue(q > 0, "precondition: allowance is non-zero");
        bytes32 hB = keccak256(abi.encode(block.chainid, address(votingB), uint256(1), V1, uint8(1), salt));
        vm.prank(V1);
        votingA.commit(
            1, keccak256(abi.encode(block.chainid, address(votingA), uint256(1), V1, uint8(1), salt)), uint96(q), 0
        );
        vm.prank(V1);
        votingB.commit(1, hB, uint96(q), 0);

        // ── (1) After commit: ballot registered, not yet revealed ──
        BallotInfo memory b1 = lens.ballotState(V1, 1);
        assertEq(b1.amount, q, "ballotState returns the committed amount");
        assertTrue(b1.R > 0, "reveal deadline is non-zero");
        assertTrue(b1.boostEnd > b1.boostStart, "boost window is a real interval");

        VotingBallotInfo memory cb = lens.votingBallot(1, V1);
        assertEq(cb.amount, q, "votingBallot amount matches the amount committed to SovereignVoting");
        assertFalse(cb.revealed, "not yet revealed");
        assertEq(cb.commitHash, hB, "commit hash matches byte for byte; an independent source (computed by the test)");

        VotingCaseInfo memory cc = lens.votingCase(1);
        assertTrue(cc.opened, "case is open");
        assertEq(uint256(cc.n), 3, "3 options");
        assertEq(cc.committed, q, "total committed");
        assertEq(cc.revealed, 0, "nobody has revealed yet");
        assertTrue(cc.E > 0 && cc.startTime > 0, "both timestamps are non-zero");

        // ── (2) Reveal, then look at pending classification ──
        vm.warp(nowTs + DELTA);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);
        vm.prank(V1);
        votingA.reveal(1, 1, salt);
        vm.prank(V1);
        votingB.reveal(1, 1, salt);

        VotingBallotInfo memory cb2 = lens.votingBallot(1, V1);
        assertTrue(cb2.revealed, "revealed flag flipped");
        assertEq(uint256(cb2.option), 1, "revealed option 1");

        (OptionVotes[] memory vp, uint256 vnext) = lens.votingVotesPage(1, 0, type(uint256).max);
        assertEq(vp.length, 4, "votes page includes the Void entry (n + 1)");
        assertEq(vnext, 0, "next");
        assertEq(vp[1].votes, q, "option 1 has votes");
        assertEq(vp[0].votes, 0, "option 0 has none (the four entries are distinguishable, not one value)");
        assertEq(vp[3].votes, 0, "void 0");
        for (uint256 i = 0; i < vp.length; ++i) {
            assertEq(uint256(vp[i].option), i, "ordered by option index");
        }

        // ── (3) Before classification: pending is non-zero ──
        vm.warp(nowTs + 9 * DELTA);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);
        (uint256 cnt, uint256 nk) = lens.classifyPending(V1, 0, 10);
        assertTrue(cnt > 0, "ballots pending classification (== 0 would pass even with the function deleted)");
        nk; // only one ballot, so the page cursor is 0; not asserted separately

        // ── (4) After classification: the key list has entries ──
        one.classifyBallots(V1, type(uint32).max);
        fund.classifyBallots(V1, type(uint32).max);

        (KeyInfo[] memory ks, uint256 knext) = lens.keysOf(V1, 0, 10);
        assertTrue(ks.length > 0, "key list is non-empty");
        assertEq(knext, 0, "all fetched in one call");
        bool sawReady;
        for (uint256 i = 0; i < ks.length; ++i) {
            KeyInfo memory k = ks[i];
            // Lock end computed on the spot from the formula: bnd(g + 1 + M) = ORIGIN + (g + 1 + M)·PERIOD.
            // Not via the `Windows.lockEnd` the implementation uses, or the implementation would check itself.
            assertEq(
                uint256(k.lockEnd),
                U0 + (uint256(k.g) + 1 + M) * DELTA,
                unicode"lockEnd == ORIGIN + (g + 1 + M)·PERIOD"
            );
            if (k.ready) {
                sawReady = true;
                assertTrue(k.W > 0, "correctly voted amount on a ready key is non-zero");
                assertTrue(k.c > 0, "commit coefficient is non-zero");
            }
        }
        assertTrue(sawReady, "at least one key is ready (otherwise the ready / W columns are still all zero)");

        _assertGlobalReads(nowTs);
    }

    /// `votingVotesPage` paging bounds: `count == 0`, `from` out of range, page by page == all at once.
    function test_lens_split_paging_bounds() public {
        bytes32 salt = keccak256("paging");
        uint256 nowTs = T0 + 80 hours;
        vm.warp(nowTs);
        _inject(2_000e18);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);
        _openMarket(1, nowTs);
        uint256 q = _quotaOfOne(1);
        vm.prank(V1);
        votingA.commit(
            1, keccak256(abi.encode(block.chainid, address(votingA), uint256(1), V1, uint8(1), salt)), uint96(q), 0
        );
        vm.prank(V1);
        votingB.commit(
            1, keccak256(abi.encode(block.chainid, address(votingB), uint256(1), V1, uint8(1), salt)), uint96(q), 0
        );

        // Votes page: total n + 1 = 4
        (OptionVotes[] memory a, uint256 na) = lens.votingVotesPage(1, 1, 0);
        assertEq(a.length, 0, "count==0");
        assertEq(na, 1, "when count == 0, next == from");

        (OptionVotes[] memory b, uint256 nb) = lens.votingVotesPage(1, 99, 5);
        assertEq(b.length, 0, "from out of range gives an empty array");
        assertEq(nb, 0, "out of range: next == 0");

        (OptionVotes[] memory all,) = lens.votingVotesPage(1, 0, type(uint256).max);
        uint256 from;
        uint256 seen;
        for (uint256 g = 0; g < 8; ++g) {
            (OptionVotes[] memory pg, uint256 nx) = lens.votingVotesPage(1, from, 1);
            if (pg.length == 0) break;
            assertEq(uint256(pg[0].option), uint256(all[seen].option), "page by page == all at once, same entry");
            assertEq(pg[0].votes, all[seen].votes, "same votes too");
            ++seen;
            if (nx == 0) break;
            from = nx;
        }
        assertEq(seen, all.length, "paging through gives exactly the full set");

        // Nonexistent market: empty array (the `creator == 0` check)
        (OptionVotes[] memory z, uint256 nz) = lens.votingVotesPage(999, 0, 10);
        assertEq(z.length, 0, "nonexistent market gives an empty array");
        assertEq(nz, 0, "next 0");
    }

    /// `previewQuota` on the Lens side: the allowance must be computed after classification.
    /// Classification only writes `W`/`X`, which lowers `lockedQ` and raises the allowance, so an allowance computed
    /// before classification is always too small; with the order reversed, the same commit passes on the
    /// single-contract layout but is rejected with `VoteQuotaExceeded` on the three-contract layout.
    function test_lens_split_previewQuota_matches_single_contract() public {
        bytes32 salt = keccak256("quota");
        uint256 nowTs = T0 + 80 hours;
        vm.warp(nowTs);
        _inject(2_000e18);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);
        _openMarket(1, nowTs);
        _openMarket(2, nowTs);

        uint256 q1 = _quotaOfOne(1);
        assertTrue(q1 > 0, "allowance");
        vm.prank(V1);
        votingA.commit(
            1, keccak256(abi.encode(block.chainid, address(votingA), uint256(1), V1, uint8(1), salt)), uint96(q1), 0
        );
        vm.prank(V1);
        votingB.commit(
            1, keccak256(abi.encode(block.chainid, address(votingB), uint256(1), V1, uint8(1), salt)), uint96(q1), 0
        );

        // Allowance on case 2: single-contract layout vs Lens, to the wei
        uint256 aQ = _quotaOfOne(2);
        QuotaPreview memory bq = lens.previewQuota(V1, 2, type(uint32).max);
        assertEq(bq.q, aQ, "allowance equal to the wei");
        assertEq(bq.stake, 1_000_000e18, "stake");
        assertEq(bq.prev, 0, "no vote on case 2 yet");
        assertTrue(bq.used > 0, "used is non-zero: the vote on case 1 occupies it (otherwise the used column is empty)");
        assertTrue(aQ > 0, "precondition: allowance remains, so this test is not comparing two zeros");
    }

    /// `test_lens_split_previewQuota_matches_single_contract` above asks about market 2, which has no vote:
    /// `prev == 0`, so the bare subtraction can never underflow.
    /// The case that actually breaks is a market where this voter has voted and the ballot is already classified
    /// as correct: after classification `_lockedQ` adds `c − X − W` for this key, so the ballot no longer counts at
    /// its original amount, hence `lockedQ < prev` and `lockedQ − prev` panics on the spot with Panic(0x11).
    function test_lens_split_previewQuota_on_classified_market_does_not_revert() public {
        bytes32 salt = keccak256("quota-classified");
        uint256 nowTs = T0 + 80 hours;
        vm.warp(nowTs);
        _inject(2_000e18);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);
        _openMarket(1, nowTs);

        uint256 q = _quotaOfOne(1);
        assertTrue(q > 0, "precondition: allowance at the start");
        vm.prank(V1);
        votingA.commit(
            1, keccak256(abi.encode(block.chainid, address(votingA), uint256(1), V1, uint8(1), salt)), uint96(q), 0
        );
        vm.prank(V1);
        votingB.commit(
            1, keccak256(abi.encode(block.chainid, address(votingB), uint256(1), V1, uint8(1), salt)), uint96(q), 0
        );

        vm.warp(nowTs + DELTA);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);
        vm.prank(V1);
        votingA.reveal(1, 1, salt);
        vm.prank(V1);
        votingB.reveal(1, 1, salt);

        vm.warp(nowTs + 9 * DELTA);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);
        one.classifyBallots(V1, type(uint32).max);
        fund.classifyBallots(V1, type(uint32).max);

        // Non-degeneracy preconditions: the vote really exists (prev non-zero) and is fully classified (no key pending)
        (uint256 pend,) = lens.classifyPending(V1, 0, type(uint32).max);
        assertEq(pend, 0, "precondition: classification done; otherwise the vote is still locked in full, no underflow");

        // The single-contract layout returns a number; the split layout must return the same number, not revert
        uint256 aQ = _quotaOfOne(1);
        QuotaPreview memory b = lens.previewQuota(V1, 1, type(uint32).max);
        assertEq(b.prev, q, "precondition: this market's prior amount is this vote's committed amount, non-zero");
        assertTrue(b.prev > 0, "precondition: prev non-zero, so the bare subtraction could underflow");
        assertEq(b.q, aQ, "allowance equal on both layouts to the wei");
    }

    /// Sections (5), (5') and (6) split out: kept in the main test they hit the legacy pipeline's 16-slot stack limit.
    function _assertGlobalReads(uint256 nowTs) internal {
        // ── (5) Global release ledger and boundaries ──
        ReleaseInfo memory rs = lens.releaseState();
        assertEq(rs.a0.asset, address(a0B), "asset 0 address");
        assertEq(rs.a1.asset, address(a1B), "asset 1 address");
        assertTrue(rs.a0.injected > 0, "injected amount is non-zero (3,000 was injected)");
        assertTrue(rs.a0.nInj > 0, "injection entry count is non-zero");
        assertTrue(rs.a0.aCut > 0 || rs.a0.relCut > 0, "release cursor has moved");
        assertEq(rs.a1.injected, 0, "asset 1 never injected: the two assets are distinct, not the same data");

        // ── (5') Pending boundaries: only non-zero once time has passed without an advance ──
        assertEq(lens.pendingBoundaries(), 0, "precondition: just advanced, no backlog");
        // Boundaries are marked only by votes (`inject` marks none); that vote marked `g+1` and `g+1+M`.
        // `g+1` was already processed by the earlier advance, and `g+1+M` is M = 30 periods later,
        // so a backlog appears only after passing it. Moving ten or so periods is not enough.
        vm.warp(nowTs + 40 * DELTA);
        assertTrue(
            lens.pendingBoundaries() > 0,
            "boundaries pending (without this state it is always 0, and deleting the function would still pass)"
        );
        ledger.advance(type(uint32).max);
        assertEq(
            lens.pendingBoundaries(),
            0,
            unicode"cleared after advance: only 0 → non-zero → 0 tells it apart from a constant 0"
        );

        // ── (6) Parameters ──
        StakingParams memory p = lens.stakingParams();
        assertEq(p.staking, address(fund), "staking");
        assertEq(p.stakeLedger, address(ledger), "stakeLedger");
        assertEq(p.voting, address(votingB), "voting");
        assertEq(p.token, address(tokB), "token");
        assertEq(p.asset0, address(a0B), "asset0");
        assertEq(p.asset1, address(a1B), "asset1");
        assertEq(p.origin, U0, "origin");
    }

    function _quotaOfOne(uint256 mid) internal returns (uint256 q) {
        (,,, uint40 st) = marketsA.brief(mid);
        (bool ok, bytes memory ret) = address(one)
            .call(abi.encodeWithSignature("previewQuota(address,uint256,uint40,uint32)", V1, mid, st, uint32(0)));
        assertFalse(ok, "reverts");
        if (ret.length < 36) return 0;
        assembly { q := mload(add(ret, 0x24)) }
    }

    function _onePreviewBoost(address u)
        internal
        returns (BoostKey[] memory keys, bool held, uint40 stopAt, uint256 tw, uint256 p0, uint256 p1)
    {
        (bool ok, bytes memory ret) = address(one).call(abi.encodeWithSignature("previewBoost(address)", u));
        assertFalse(ok, "reverts");
        bytes memory body;
        assembly {
            body := add(ret, 4)
            mstore(body, sub(mload(ret), 4))
        }
        (keys, held, stopAt, tw, p0, p1) = abi.decode(body, (BoostKey[], bool, uint40, uint256, uint256, uint256));
    }

    // ══════════════ Views never revert on any input ══════════════

    /// Leaves one key in each of two periods (the `classifyPending` overflow needs `j ≥ 1` to get past the
    /// up-front guard, and `j = max(fromKey, unreadyHead)`, so the key list needs at least two entries).
    function _twoPeriodKeys() internal {
        bytes32 salt = keccak256("il2");
        uint256 u1 = T0 + 80 hours;
        vm.warp(u1);
        _inject(3_000e18);
        one.advance(type(uint32).max);
        fund.advance(type(uint32).max);

        _openMarket(1, u1);
        uint256 q1 = _quotaOfOne(1);
        assertTrue(q1 > 0, "precondition: allowance is non-zero");
        vm.prank(V1);
        votingB.commit(
            1, keccak256(abi.encode(block.chainid, address(votingB), uint256(1), V1, uint8(1), salt)), uint96(q1), 0
        );
        vm.warp(u1 + DELTA);
        fund.advance(type(uint32).max);
        vm.prank(V1);
        votingB.reveal(1, 1, salt);

        // Second period: open another case, so the key is certainly different
        uint256 u2 = u1 + 5 * DELTA;
        vm.warp(u2);
        fund.advance(type(uint32).max);
        _openMarket(2, u2);
        // Use the split layout's own allowance: the first vote still occupies part of it there, so it is lower than
        // the single-contract layout's
        uint256 q2 = lens.previewQuota(V1, 2, type(uint32).max).q;
        assertTrue(q2 > 0, "precondition: the second period has allowance too");
        vm.prank(V1);
        votingB.commit(
            2, keccak256(abi.encode(block.chainid, address(votingB), uint256(2), V1, uint8(1), salt)), uint96(q2), 0
        );
        vm.warp(u2 + DELTA);
        fund.advance(type(uint32).max);
        vm.prank(V1);
        votingB.reveal(2, 1, salt);

        vm.warp(u2 + 2 * DELTA);
        fund.advance(type(uint32).max);
    }

    /// `classifyPending` must not revert for a huge `maxKeys`.
    ///
    /// Paging always computes `end = count > total − from ? total : from + count`, never the add-then-compare
    /// form `min(from + count, total)`, so no `count` (including `type(uint256).max`) overflows and the view does
    /// not revert. Every Lens view, for any input and any switch state, must not revert given enough gas.
    function test_lens_split_classifyPending_maxKeys_never_overflows() public {
        _twoPeriodKeys();

        (KeyInfo[] memory ks,) = lens.keysOf(V1, 0, 10);
        assertTrue(ks.length >= 2, "precondition: >= 2 keys, else the cursor stays 0 and cannot pass the guard");

        // Negative control: a small maxKeys has always worked, showing this test is not "the whole function is broken"
        (bool okSmall,) = address(lens)
            .staticcall(
                abi.encodeWithSignature("classifyPending(address,uint256,uint256)", V1, uint256(0), uint256(10))
            );
        assertTrue(okSmall, "small maxKeys passes anyway (negative control)");

        // fromKey = 0 also breaks: the cursor is `j = max(fromKey, unreadyHead)`;
        // with one key classified and one not, `unreadyHead == 1`, and `1 + max` overflows.
        (bool ok0,) = address(lens)
            .staticcall(
                abi.encodeWithSignature("classifyPending(address,uint256,uint256)", V1, uint256(0), type(uint256).max)
            );
        assertTrue(ok0, "fromKey = 0 with max maxKeys: unreadyHead >= 1 makes the cursor non-zero, same overflow");

        // fromKey = 1: j = 1, `1 + max` overflows
        (bool ok1, bytes memory ret) = address(lens)
            .staticcall(
                abi.encodeWithSignature("classifyPending(address,uint256,uint256)", V1, uint256(1), type(uint256).max)
            );
        assertTrue(ok1, "no input may revert; with fromKey >= 1 and maxKeys at the max, j + maxKeys overflows");

        (uint256 cnt, uint256 nk) = abi.decode(ret, (uint256, uint256));
        assertEq(nk, 0, "maxKeys at the max scans to the end in one call, cursor back to 0");
        cnt; // the exact count is asserted elsewhere; this test only checks no-revert and the cursor

        // A few more inputs: zero address, huge fromKey
        (bool ok2,) = address(lens)
            .staticcall(
                abi.encodeWithSignature(
                    "classifyPending(address,uint256,uint256)", address(0), type(uint256).max, type(uint256).max
                )
            );
        assertTrue(ok2, "zero address with both arguments at the max does not revert");
    }
}
