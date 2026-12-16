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
import {QuotaPreview, UnstakePreview} from "../../src/interfaces/LensTypes.sol";
import {VoteQuotaExceeded, InsufficientUnlocked} from "../../src/interfaces/UnrigErrors.sol";

/// `previewUnstake` and `previewQuota` match the checks on the corresponding execution paths bit for bit.
///
/// The risk is a frontend acting on the numbers `preview*` shows while the execution side rejects them: the preview
/// lies, no funds are lost on-chain, but every click burns gas for nothing; or worse, something that should be
/// blocked is not.
///
/// Both tests set up a ballot that has matured but is still unclassified. If the preview got the order of
/// classifying and reading wrong, its reading would be one step too low, while the execution side decides on the
/// post-classification value. So "one wei over must be blocked, the exact amount must pass" catches errors in both
/// the reading itself and the consistency between the two sides.
///
/// Expected values are all computed in the test, not taken from the implementation:
///   · the allowance by hand from the `_quota` formula (derivation in the comments on the constants; same numbers as
///     `test/unit/LensQuotaOrder.t.sol`);
///   · the unstakeable amount as `free = stake − lockedUpper` (saturating subtraction): once this ballot is classified,
///     the key's coefficient `c − X − W` drops to zero ⇒ `lockedUpper = 0` ⇒ `free = the full staked amount`.
contract LensPreviewGateTest is TestBase {
    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;

    address constant CREATOR = address(0xC0);
    address constant V1 = address(0xE001);

    uint256 constant STAKE = 1_000_000e18;

    /// First commit: `used = 0`, `hist = STAKE` ⇒ `q = STAKE / 10` (WP Ch.5, "Voting Eligibility and Allowance")
    uint256 constant EXP_Q_FIRST = 100_000e18;
    /// Allowance in another market after the first ballot is classified: that key's coefficient is zero ⇒ `used = 0`
    /// ⇒ same formula as above
    uint256 constant EXP_Q_AFTER_CLASSIFY = 100_000e18;
    /// Lock upper bound and unstakeable amount after the first ballot is classified
    uint256 constant EXP_LOCKED_AFTER_CLASSIFY = 0;
    uint256 constant EXP_FREE_AFTER_CLASSIFY = STAKE;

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
        assertEq(address(voting), pVoting, "predicted voting");
    }

    function _openMarket(uint256 mid, uint256 nowTs) internal {
        markets.setBrief(mid, CREATOR, uint40(nowTs - 121 hours), 3, uint40(nowTs - 200 hours));
    }

    function _hash(uint256 mid, bytes32 salt) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), mid, V1, uint8(1), salt));
    }

    /// Sets up a ballot that has matured but is still unclassified:
    /// day 1 commits in market 1 (with no classification budget) → day 2 reveals → run on to day 10 without
    /// classifying once. Returns the day-10 timestamp and also opens market 2.
    function _pendingBallotScene(bytes32 salt) internal returns (uint256 u2) {
        uint256 u1 = T0 + 80 hours;
        vm.warp(u1);
        fund.advance(type(uint32).max);
        _openMarket(1, u1);

        (,,, uint40 st1) = markets.brief(1);
        uint256 q1 = vote.quotaOf(V1, 1, st1);
        assertEq(
            q1,
            EXP_Q_FIRST,
            unicode"precondition: first allowance is 100,000e18 = min((hist − used)/10, stake − used)"
        );
        vm.prank(V1);
        voting.commit(1, _hash(1, salt), uint96(q1), 0);

        vm.warp(u1 + DELTA);
        fund.advance(type(uint32).max);
        vm.prank(V1);
        voting.reveal(1, 1, salt);

        u2 = u1 + 9 * DELTA;
        vm.warp(u2);
        fund.advance(type(uint32).max);
        _openMarket(2, u2);

        (uint256 pend,) = lens.classifyPending(V1, 0, type(uint32).max);
        assertTrue(
            pend > 0,
            "precondition: a ballot really is pending classification; without one the preview's read order is invisible"
        );
    }

    // ══════════════ (1) previewQuota ↔ commit gate ══════════════

    /// `previewQuota` matches the allowance check on the execution path bit for bit.
    ///
    /// The frontend shows `previewQuota(...).q` as "how much you can still vote". That number must be exactly the
    /// execution-side gate:
    ///   · exactly this amount must go through (if it does not, the preview overstated and the user wasted gas);
    ///   · one wei more must be stopped by `VoteQuotaExceeded(amount, quota)`, and the `quota` in the revert data must
    ///     match the preview's number bit for bit (otherwise the two sides are not even using the same formula).
    ///
    /// If the preview got the "classify first, then read the allowance" order backwards, `q` would be one step too low
    /// (90,000e18), so the `q + 1` commit would pass on the execution side: `expectRevert` sees no revert, and this
    /// test fails on "should have been blocked but was not".
    function test_previewQuota_equals_the_commit_gate() public {
        bytes32 salt = keccak256("il3-quota");
        _pendingBallotScene(salt);

        QuotaPreview memory pv = lens.previewQuota(V1, 2, type(uint32).max);
        assertEq(pv.q, EXP_Q_AFTER_CLASSIFY, "previewed allowance, computed by the allowance rule, is 100,000e18");
        assertTrue(pv.q > 0, "precondition: the allowance is nonzero, so the two checks below are not trivial");

        // (1) One wei more: must be stopped by the allowance gate, and `quota` in the revert data must match the
        // preview bit for bit
        vm.expectRevert(abi.encodeWithSelector(VoteQuotaExceeded.selector, pv.q + 1, pv.q));
        vm.prank(V1);
        voting.commit(2, _hash(2, salt), uint96(pv.q + 1), type(uint32).max);

        // (2) Exactly this amount: must go through
        vm.prank(V1);
        voting.commit(2, _hash(2, salt), uint96(pv.q), type(uint32).max);
        QuotaPreview memory after_ = lens.previewQuota(V1, 2, type(uint32).max);
        assertEq(after_.prev, EXP_Q_AFTER_CLASSIFY, "this commit really was escrowed at the previewed amount");
    }

    // ══════════════ (2) previewUnstake ↔ unstake gate ══════════════

    /// The other half: `previewUnstake` matches the check on the execution path bit for bit.
    ///
    /// Same setup (a ballot pending classification). Once classified, that ballot no longer locks any stake, so from
    /// `free = stake − lockedUpper`: `lockedUpper = 0`, `free = 1,000,000e18`.
    ///   · one wei more must be stopped by `InsufficientUnlocked(amount, free, locked)`, with `free` / `locked` in the
    ///     revert data matching the preview bit for bit;
    ///   · exactly `free` must unstake, leaving the stake at zero.
    ///
    /// If the preview got the "classify first, then read the key ledger from the raw slots" order backwards, `free`
    /// would be 100,000e18 short, so the `free + 1` unstake would go through on the execution side; this test likewise
    /// fails on "should have been blocked but was not".
    function test_previewUnstake_equals_the_unstake_gate() public {
        _pendingBallotScene(keccak256("il3-unstake"));

        UnstakePreview memory pu = lens.previewUnstake(V1, type(uint32).max);
        assertEq(pu.stake, STAKE, "precondition: the stake is the 1,000,000e18 staked at the start");
        assertEq(
            pu.lockedUpper,
            EXP_LOCKED_AFTER_CLASSIFY,
            unicode"after classification the key's coefficient c − X − W is zero ⇒ lock upper bound is 0"
        );
        assertEq(pu.free, EXP_FREE_AFTER_CLASSIFY, unicode"free = stake − lockedUpper = the full 1,000,000e18");

        // (1) One wei more: must be stopped by the unstake gate, and all three arguments must match the preview
        // bit for bit
        vm.expectRevert(abi.encodeWithSelector(InsufficientUnlocked.selector, pu.free + 1, pu.free, pu.lockedUpper));
        vm.prank(V1);
        fund.unstake(uint96(pu.free + 1), type(uint32).max);

        // (2) Exactly free: must unstake
        vm.prank(V1);
        fund.unstake(uint96(pu.free), type(uint32).max);
        assertEq(
            lens.stakeOf(V1), 0, "unstaking the previewed amount leaves zero: preview neither over- nor understated"
        );
        assertEq(tok.balanceOf(V1), 2_000_000e18, "tokens really came back (1,000,000 kept + 1,000,000 unstaked)");
    }
}
