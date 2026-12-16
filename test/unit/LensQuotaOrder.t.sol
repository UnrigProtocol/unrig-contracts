// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, MarketsStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {Outcome} from "../../src/Outcome.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakeLedger} from "../../src/split/StakeLedger.sol";
import {StakeFund} from "../../src/split/StakeFund.sol";
import {StakeVote} from "../../src/split/StakeVote.sol";
import {LensStake} from "../../src/split/LensStake.sol";
import {QuotaPreview} from "../../src/interfaces/LensTypes.sol";

/// Read order in `LensStake.previewQuota`.
///
/// In `LensStake.previewQuota` the three lines are
/// ```
///     IStaking(STAKING).classifyBallots(voter, maxClassify);
///     q.prev = StakeRaw.ballotRaw(STAKING, voter, mid).amount;
///     q.q    = IVoteAllowance(VOTE).quotaOf(voter, mid, startTime);
/// ```
/// The allowance must be computed after classification: `previewQuota` must first call `classifyBallots`,
/// which writes state, and only then read the raw slots.
///
/// Why the two existing tests in `test/unit/LensSplit.t.sol` would pass either way:
///   · `test_lens_split_previewQuota_matches_single_contract` asks about market 2, just opened, while no ballot is
///     waiting for classification: the allowance is the same before and after classification, so a reversed
///     order goes unnoticed;
///   · `test_lens_split_previewQuota_on_classified_market_does_not_revert` calls `fund.classifyBallots(V1, max)`
///     itself before calling `previewQuota` (its own precondition `pend == 0` says so), so again the number is
///     the same before and after classification.
/// To catch the defect, the setup needs a ballot that has matured but is not yet classified, so that the two
/// numbers actually differ.
///
/// All expected values are worked out by hand, not taken from the implementation. The `_quota` formula:
///   `hist = _balBefore(voter, nowTs − 72h)` (no next minter registered ⇒ uncapped);
///   `used = max(lockedQ(voter, nowTs) − prev, 0)`;
///   `lit  = (hist − used) / 10` (a tenth; WP Ch.5, "Voting Eligibility and Allowance"); `phys = stake − used`;
///   `q = min(lit, phys)`.
/// In this fixture all five quantities are integers worked out by hand; see the derivations on the three
/// `EXP_*` constants.
contract LensQuotaOrderTest is TestBase {
    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;

    address constant CREATOR = address(0xC0);
    address constant V1 = address(0xE001);

    /// Staked amount: staked once, never changed afterwards
    uint256 constant STAKE = 1_000_000e18;

    /// (1) Allowance before the first vote: `used = 0`, `hist = STAKE`
    ///    ⇒ `lit = 1_000_000e18 / 10 = 100_000e18`, `phys = 1_000_000e18` ⇒ `q = 100_000e18`
    uint256 constant EXP_Q_FIRST = 100_000e18;

    /// (2) Allowance on another market while the first ballot is not yet classified: that ballot is locked at its
    ///    full amount ⇒ `used = 100_000e18`, `hist = 1_000_000e18`
    ///    ⇒ `lit = (1_000_000 − 100_000)e18 / 10 = 90_000e18`, `phys = 900_000e18` ⇒ `q = 90_000e18`
    uint256 constant EXP_Q_BEFORE_CLASSIFY = 90_000e18;

    /// (3) Allowance on the same market as (2) after the first ballot is classified: classification writes `W`/`X`,
    ///    the key's coefficient `c − X − W` drops to zero ⇒ `used = 0` ⇒ same as (1) ⇒ `q = 100_000e18`
    uint256 constant EXP_Q_AFTER_CLASSIFY = 100_000e18;

    AdminStub admin;
    MarketsStub markets;
    Token tok;
    ERC20Mock a0;
    ERC20Mock a1;
    StakeLedger ledger;
    StakeFund fund;
    StakeVote vote;
    Outcome outc;
    SovereignVoting voting;
    LensStake lens;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        _deployThree();
        lens = new LensStake(address(markets), address(voting), address(fund), address(ledger), address(vote));

        tok.transfer(V1, 2_000_000e18);
        vm.startPrank(V1);
        tok.approve(address(fund), type(uint256).max);
        fund.stake(uint96(STAKE), 0);
        vm.stopPrank();
    }

    function _addr(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _cfg(address c_, address l_, address st_) internal view returns (StakingCfg memory c) {
        c = StakingCfg({
            voting: c_,
            token: address(tok),
            asset0: address(a0),
            asset1: address(a1),
            converter: address(0xC0f7),
            ledger: l_,
            staking: st_,
            u0: U0,
            minterIndex: 0
        });
    }

    function _deployThree() internal {
        admin = new AdminStub();
        markets = new MarketsStub();
        tok = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0 = new ERC20Mock("DAI", "DAI", 18);
        a1 = new ERC20Mock("WETH", "WETH", 18);
        uint64 n = vm.getNonce(address(this));
        address pFund = _addr(address(this), n + 1);
        address pVote = _addr(address(this), n + 2);
        address pVoting = _addr(address(this), n + 4);
        ledger = new StakeLedger(_cfg(pVoting, address(0), pFund));
        fund = new StakeFund(_cfg(pVoting, address(ledger), pFund), pVote);
        vote = new StakeVote(pVoting, address(fund), address(tok), U0, 0);
        outc = new Outcome(address(markets), address(admin), pVoting);
        voting = new SovereignVoting(address(vote), address(outc), U0);
        assertEq(address(fund), pFund, "predicted fund");
        assertEq(address(vote), pVote, "predicted vote");
        assertEq(address(voting), pVoting, "predicted voting");
    }

    function _openMarket(uint256 mid, uint256 nowTs) internal {
        markets.setBrief(mid, CREATOR, uint40(nowTs - 121 hours), 3, uint40(nowTs - 200 hours));
    }

    function _commit(uint256 mid, uint256 amt, bytes32 salt) internal {
        vm.prank(V1);
        voting.commit(
            mid, keccak256(abi.encode(block.chainid, address(voting), mid, V1, uint8(1), salt)), uint96(amt), 0
        );
    }

    /// Allowance straight from the vote ledger, bypassing the Lens: no classification, so it returns the
    /// before-classification number
    function _quotaRaw(uint256 mid) internal returns (uint256) {
        (,,, uint40 st) = markets.brief(mid);
        return vote.quotaOf(V1, mid, st);
    }

    /// The allowance must be computed after classification.
    ///
    /// Setup: vote on market 1 on day 1 → reveal on day 2 → move on to day 10 (the ballot should long since have
    /// been classified) without calling `classifyBallots` even once. At that point:
    ///   · allowance asked before classification → the ballot is still locked at its full 100,000e18
    ///     → `q = 90,000e18`;
    ///   · allowance asked after classification → the key's coefficient drops to zero → `q = 100,000e18`.
    /// The two differ by 10,000e18, and `previewQuota` must return the latter.
    ///
    /// Move `q.q = quotaOf(...)` before `classifyBallots` and this test's
    /// `assertEq(pv.q, EXP_Q_AFTER_CLASSIFY)` gets 90,000e18 and fails.
    function test_previewQuota_is_computed_after_classification() public {
        bytes32 salt = keccak256("w31");
        uint256 u1 = T0 + 80 hours;
        vm.warp(u1);
        fund.advance(type(uint32).max);
        _openMarket(1, u1);

        // Day 1: the first allowance, computed now, is committed in full
        uint256 q1 = _quotaRaw(1);
        assertEq(q1, EXP_Q_FIRST, "allowance rule: with used = 0, q = hist/10 = 100,000e18");
        _commit(1, q1, salt);

        // Day 2: reveal
        vm.warp(u1 + DELTA);
        fund.advance(type(uint32).max);
        vm.prank(V1);
        voting.reveal(1, 1, salt);

        // Day 10: the ballot matured long ago, but classification is deliberately never called
        uint256 u2 = u1 + 9 * DELTA;
        vm.warp(u2);
        fund.advance(type(uint32).max);
        _openMarket(2, u2);

        // -- Non-degeneracy preconditions (these alone do not catch the defect) --
        (uint256 pend,) = lens.classifyPending(V1, 0, type(uint32).max);
        assertTrue(
            pend > 0,
            "precondition: a ballot is pending classification; without one both numbers match and the order is hidden"
        );
        uint256 qBefore = _quotaRaw(2);
        assertEq(
            qBefore,
            EXP_Q_BEFORE_CLASSIFY,
            unicode"precondition: before classification, allowance = (1,000,000 − 100,000)/10 = 90,000e18"
        );
        assertTrue(
            EXP_Q_AFTER_CLASSIFY > EXP_Q_BEFORE_CLASSIFY,
            "precondition: the two expected values differ, so this test does not compare two equal numbers"
        );

        // -- The assertion that catches the defect --
        QuotaPreview memory pv = lens.previewQuota(V1, 2, type(uint32).max);
        assertEq(
            pv.q,
            EXP_Q_AFTER_CLASSIFY,
            "previewQuota must return the after-classification allowance 100,000e18; the reversed order gives 90,000e18"
        );

        // Also pin the other three fields read in the same batch, in case q is right but other fields are shifted
        assertEq(pv.prev, 0, "no vote on market 2 yet, prev = 0");
        assertEq(pv.stake, STAKE, "stake is still 1,000,000e18 (classification does not touch it)");
        assertEq(pv.used, 0, "after classification the market 1 ballot no longer uses allowance; used is 0");
    }

    /// The reverse test of the same rule: classify first, then ask for the same number.
    /// Here the number is the same before and after classification, and `previewQuota` must still return
    /// 100,000e18. This separates "reversed order" from "the function is broken altogether" (negative control).
    function test_preclassified_gives_the_same_number() public {
        bytes32 salt = keccak256("w31b");
        uint256 u1 = T0 + 80 hours;
        vm.warp(u1);
        fund.advance(type(uint32).max);
        _openMarket(1, u1);
        _commit(1, _quotaRaw(1), salt);

        vm.warp(u1 + DELTA);
        fund.advance(type(uint32).max);
        vm.prank(V1);
        voting.reveal(1, 1, salt);

        uint256 u2 = u1 + 9 * DELTA;
        vm.warp(u2);
        fund.advance(type(uint32).max);
        fund.classifyBallots(V1, type(uint32).max); // ← this test classifies first
        _openMarket(2, u2);

        (uint256 pend,) = lens.classifyPending(V1, 0, type(uint32).max);
        assertEq(pend, 0, "precondition: classification already done (this test is the negative control)");
        assertEq(
            _quotaRaw(2),
            EXP_Q_AFTER_CLASSIFY,
            "precondition: after classification, the vote ledger itself returns 100,000e18"
        );

        QuotaPreview memory pv = lens.previewQuota(V1, 2, type(uint32).max);
        assertEq(pv.q, EXP_Q_AFTER_CLASSIFY, "with classification done, both paths agree; the order cannot show here");
    }
}
