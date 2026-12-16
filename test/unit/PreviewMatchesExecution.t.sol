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
import {PayOut, BallotRaw, BallotState} from "../../src/interfaces/UnrigTypes.sol";
import {PreviewClaim, PreviewQuota, NothingToClaim} from "../../src/interfaces/UnrigErrors.sol";

/// I9 "preview = execution":
///   in the same block and state, `previewClaim`'s `amount0/1` equals what the following `claimReward` pays out;
///   `previewQuota.q` equals the cap the following increase is allowed up to.
///
/// "Equals the cap" has to be pinned from both sides: `q` goes through and `q + 1` must be blocked.
/// Pinning only "`q` goes through" would still pass if the implementation reported half of `q`.
contract PreviewMatchesExecutionTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address[3] V = [address(0x9901), address(0x9902), address(0x9903)];

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;
    bytes32 constant SALT = keccak256("i9");

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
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

        for (uint256 i = 0; i < V.length; ++i) {
            unrig.transfer(V[i], 3_000_000e18);
            vm.startPrank(V[i]);
            unrig.approve(address(stk), type(uint256).max);
            stk.stake(uint96(500_000e18 * (i + 1)), 0);
            vm.stopPrank();
        }
    }

    function _addr(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _inject(uint256 amt0, uint256 amt1) internal {
        if (amt0 != 0) {
            a0.mint(address(stk), amt0);
            stk.inject(address(a0));
        }
        if (amt1 != 0) {
            a1.mint(address(stk), amt1);
            stk.inject(address(a1));
        }
    }

    function _h(uint256 mid, address v, uint8 opt) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), mid, v, opt, SALT));
    }

    /// `previewClaim` is a reverting preview: it runs the execution code and always reverts with `PreviewClaim`,
    /// carrying four values out. It never reports `NothingToClaim`; that gate exists only in `claimReward`, when both
    /// assets are 0.
    function _previewClaim(address u, uint32 mc) internal returns (uint256 p0, uint256 p1, bool more, bool held) {
        (bool ok, bytes memory ret) = address(stk).call(abi.encodeWithSignature("previewClaim(address,uint32)", u, mc));
        assertFalse(ok, "previews always revert");
        assertEq(_sel(ret), PreviewClaim.selector, "the revert is PreviewClaim, not some other error");
        uint256 m;
        uint256 h;
        assembly {
            p0 := mload(add(ret, 0x24))
            p1 := mload(add(ret, 0x44))
            m := mload(add(ret, 0x64))
            h := mload(add(ret, 0x84))
        }
        return (p0, p1, m != 0, h != 0);
    }

    function _sel(bytes memory ret) internal pure returns (bytes4 s) {
        if (ret.length < 4) return bytes4(0);
        assembly { s := mload(add(ret, 0x20)) }
    }

    function _previewQuota(address v, uint256 mid, uint32 mc) internal returns (uint256 q) {
        (,,, uint40 st) = markets.brief(mid);
        (bool ok, bytes memory ret) =
            address(stk).call(abi.encodeWithSignature("previewQuota(address,uint256,uint40,uint32)", v, mid, st, mc));
        assertFalse(ok, "previews always revert");
        assertEq(_sel(ret), PreviewQuota.selector, "the revert is PreviewQuota");
        assembly { q := mload(add(ret, 0x24)) }
    }

    /// Commits with `amount` as the new total for this market; returns whether it went through
    function _tryCommit(address u, uint256 mid, uint256 amount) internal returns (bool) {
        vm.prank(u);
        (bool ok,) = address(voting)
            .call(
                abi.encodeWithSignature(
                    "commit(uint256,bytes32,uint96,uint32)", mid, _h(mid, u, 1), uint96(amount), uint32(0)
                )
            );
        return ok;
    }

    // ───── I9 first half: preview = payout ─────

    /// In the same block: preview first, then actually claim. Both outcomes must match:
    /// a preview of 0 means execution must stop with `NothingToClaim` (not silently transfer 0);
    /// a nonzero preview means execution must transfer exactly that amount, to the wei.
    /// Returns whether anything was paid.
    function _claimMatchesPreview(uint256 vi, uint32 mc, string memory tag) internal returns (bool) {
        address u = V[vi];
        (uint256 p0, uint256 p1,,) = _previewClaim(u, mc);

        uint256 b0 = a0.balanceOf(u);
        uint256 b1 = a1.balanceOf(u);
        vm.prank(u);
        (bool ok, bytes memory ret) =
            address(stk).call(abi.encodeWithSignature("claimReward((bool,bool),uint32)", PayOut(false, false), mc));

        if (p0 == 0 && p1 == 0) {
            assertFalse(ok, string.concat(tag, " preview is 0, execution must be blocked"));
            assertEq(_sel(ret), NothingToClaim.selector, string.concat(tag, " blocked with NothingToClaim"));
            assertEq(a0.balanceOf(u), b0, string.concat(tag, " blocked means not a single wei moves"));
            assertEq(a1.balanceOf(u), b1, string.concat(tag, " blocked means not a single wei moves"));
            return false;
        }
        assertTrue(ok, string.concat(tag, " preview is nonzero, execution must go through"));
        assertEq(a0.balanceOf(u) - b0, p0, string.concat(tag, " asset0 preview = payout"));
        assertEq(a1.balanceOf(u) - b1, p1, string.concat(tag, " asset1 preview = payout"));
        return true;
    }

    /// Plain dividend accrual, no ballots
    function test_preview_claim_equals_payout() public {
        vm.warp(T0 + 10 hours);
        _inject(10_000e18, 4e18);

        uint256 total0;
        for (uint256 d = 2; d <= 14; d += 3) {
            vm.warp(T0 + 10 hours + d * DELTA);
            stk.advance(type(uint32).max);
            if (d == 8) _inject(2_000e18, 1e18);
            uint256 before = a0.balanceOf(V[0]);
            _claimMatchesPreview(0, type(uint32).max, string.concat("d", _u(d)));
            total0 += a0.balanceOf(V[0]) - before;
        }
        assertTrue(total0 > 0, "something was actually claimed, otherwise this test is 0 == 0");
    }

    /// With ballots pending classification: `maxClassify` changes how far settlement can get, so preview and
    /// execution must apply the same `maxClassify`. Checked once for each of two budgets.
    function test_preview_claim_with_pending_ballots() public {
        uint256 nowTs = T0 + 80 hours;
        vm.warp(nowTs);
        _inject(12_000e18, 3e18);
        stk.advance(type(uint32).max);

        markets.setBrief(1, CREATOR, uint40(nowTs - 121 hours), 3, uint40(nowTs - 200 hours));
        for (uint256 i = 0; i < V.length; ++i) {
            uint256 q = _previewQuota(V[i], 1, 0);
            assertTrue(q > 0, "has an allowance");
            vm.prank(V[i]);
            voting.commit(1, _h(1, V[i], 1), uint96(q), 0);
        }
        vm.warp(nowTs + DELTA);
        stk.advance(type(uint32).max);
        for (uint256 i = 0; i < V.length; ++i) {
            vm.prank(V[i]);
            voting.reveal(1, 1, SALT);
        }

        // Past R: the ballots are final but not yet classified
        vm.warp(nowTs + 9 * DELTA);
        stk.advance(type(uint32).max);
        BallotRaw memory br = stk.ballotRaw(V[0], 1);
        assertEq(uint256(br.state), uint256(uint8(BallotState.OPEN)), "precondition: ballot not classified yet");
        assertTrue(uint256(br.R) <= block.timestamp, "precondition: R has passed, so the ballot is due");

        // Budget 0 and full classification give different amounts: `maxClassify` really affects the books,
        // so this test is not comparing a number with itself
        (uint256 z0,,,) = _previewClaim(V[0], 0);
        (uint256 f0,,,) = _previewClaim(V[0], type(uint32).max);
        assertTrue(f0 > z0, "full classification settles more than budget 0 (the budget really takes effect)");

        // Each preview must equal its own payout: first claim with budget 0
        assertTrue(_claimMatchesPreview(0, 0, "budget0"), "this claim really paid");
        // Then, in the same block, claim with full classification; the remainder must match too
        assertTrue(_claimMatchesPreview(0, type(uint32).max, "fullclassify"), "this claim paid too");

        // The boost has been credited; accrue some more, then claim
        vm.warp(nowTs + 14 * DELTA);
        stk.advance(type(uint32).max);
        _claimMatchesPreview(0, type(uint32).max, "after boost");
        _claimMatchesPreview(1, type(uint32).max, "another staker");
    }

    /// Nothing to claim: the preview gives 0, and execution stops with `NothingToClaim` without moving a wei
    function test_preview_zero_matches_nothing_to_claim() public {
        vm.warp(T0 + 3 * DELTA);
        stk.advance(type(uint32).max);
        (uint256 p0, uint256 p1,,) = _previewClaim(V[0], type(uint32).max);
        assertEq(p0, 0, "nothing injected, asset0 must be 0");
        assertEq(p1, 0, "nothing injected, asset1 must be 0");
        assertFalse(_claimMatchesPreview(0, type(uint32).max, "zero claim"), "really paid nothing");

        // Positive control: after an injection the same staker can claim, so the check above is not empty for some
        // other reason
        _inject(1_000e18, 0);
        vm.warp(T0 + 6 * DELTA);
        stk.advance(type(uint32).max);
        assertTrue(_claimMatchesPreview(0, type(uint32).max, "after inject"), "claimable after an injection");
    }

    // ───── I9 second half: previewed allowance = cap on increases ─────

    /// `q` goes through and `q + 1` is blocked. Both sides are pinned: pinning only one would still pass if the
    /// implementation reported half of `q` (it would go through and stay in range).
    ///
    /// Note that `q` caps this market's total, not the increment: `used = lockedQ − prev` adds this market's previous
    /// amount back (`StakingPersonal._quota`), so previewing again after committing the full amount gives the same `q`.
    function test_preview_quota_is_the_exact_cap() public {
        uint256 nowTs = T0 + 80 hours;
        vm.warp(nowTs);
        _inject(5_000e18, 1e18);
        stk.advance(type(uint32).max);
        markets.setBrief(1, CREATOR, uint40(nowTs - 121 hours), 3, uint40(nowTs - 200 hours));

        for (uint256 i = 0; i < V.length; ++i) {
            uint256 q = _previewQuota(V[i], 1, 0);
            assertTrue(q > 0, "has an allowance");

            // One wei over: must be blocked (the revert leaves no trace and does not affect the next step)
            assertFalse(_tryCommit(V[i], 1, q + 1), "one wei over must be blocked");
            // Exactly q: goes through
            assertTrue(_tryCommit(V[i], 1, q), "exactly q must pass");
            (uint96 amt,,) = voting.ballotOf(1, V[i]);
            assertEq(uint256(amt), q, "the committed amount is the previewed number");

            // Preview again after committing the full amount: the cap is unchanged (this market's previous amount is
            // added back) and is still the exact cap
            uint256 q2 = _previewQuota(V[i], 1, 0);
            assertEq(q2, q, "the cap is on this market's total and does not move with one's own committed amount");
            assertFalse(_tryCommit(V[i], 1, q2 + 1), "after committing the full amount, one wei over is still blocked");
        }
    }

    /// Raising to the cap in steps: each round's `q` must be the exact cap at that moment; everything up to `q`
    /// passes, and one wei past it is blocked at once
    function test_preview_quota_stays_exact_across_increments() public {
        uint256 nowTs = T0 + 80 hours;
        vm.warp(nowTs);
        _inject(5_000e18, 1e18);
        stk.advance(type(uint32).max);
        markets.setBrief(1, CREATOR, uint40(nowTs - 121 hours), 3, uint40(nowTs - 200 hours));

        address u = V[2];
        uint256 q0 = _previewQuota(u, 1, 0);
        assertTrue(q0 > 0, "has an allowance at the start");

        uint256 total;
        for (uint256 r = 1; r <= 3; ++r) {
            uint256 q = _previewQuota(u, 1, 0);
            assertEq(q, q0, string.concat("round ", _u(r), ": the cap is still the same total cap"));
            assertFalse(_tryCommit(u, 1, q + 1), string.concat("round ", _u(r), ": one wei over is blocked"));
            total = (q0 * r) / 3;
            assertTrue(_tryCommit(u, 1, total), string.concat("round ", _u(r), ": raising to ", _u(r), "/3 must pass"));
            (uint96 amt,,) = voting.ballotOf(1, u);
            assertEq(uint256(amt), total, "the total is what this round raised it to");
        }
        assertEq(total, q0, "after three rounds the cap is reached exactly");
    }
}
